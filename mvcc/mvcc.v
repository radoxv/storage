// Module mvcc provides transactional multi-version concurrency control: Version visibility,
// pinned Snapshot handles, VersionChain traversal, thread-safe MvccStore with separate
// Read Committed and Snapshot Isolation semantics, First-Committer-Wins two-phase commit
// preparation (prepare_commit / publish_prepared / abort_prepared), ref-counted MvccTx
// destroy-safe unpinning, ordered range scanning, recovery seeding, and exact reader-safe Vacuum.
// Layer 2: zero internal storage.* imports.
module mvcc

import base.errors
import sync
import sync.stdatomic

// Local stable error codes for module storage.mvcc (40500..40599).
pub const err_invalid_config = 40501
pub const err_uninitialized = 40502
pub const err_closed = 40503
pub const err_write_conflict = 40504
pub const err_tx_not_active = 40505
pub const err_invalid_snapshot = 40506
pub const err_limit_exceeded = 40507
pub const err_invalid_key = 40508
pub const err_overflow = 40509
pub const err_invalid_horizon = 40510

// IsolationLevel selects the explicit transaction isolation contract.
// Zero value .unset fails closed.
pub enum IsolationLevel {
	unset
	read_committed
	snapshot_isolation
}

// ConflictPolicy selects concurrent write-write conflict handling.
// Zero value .unset fails closed.
pub enum ConflictPolicy {
	unset
	first_committer_wins
}

// VersionState tracks the transactional commit lifecycle of a single Version.
pub enum VersionState {
	unset
	uncommitted
	committed
	aborted
}

// ScanBoundMode specifies one endpoint for ordered MVCC range scans.
pub enum ScanBoundMode {
	unset
	unbounded
	inclusive
	exclusive
}

struct StoreIdCounter {
mut:
	next u64 = 1
}

const store_id_counter = StoreIdCounter{}

fn next_store_id() !u64 {
	ptr := unsafe { &u64(&store_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'store id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

fn clone_bytes(src []u8) []u8 {
	if src.len == 0 {
		return []u8{}
	}
	mut dst := []u8{len: src.len, cap: src.len}
	unsafe {
		vmemcpy(dst.data, src.data, src.len)
	}
	return dst
}

fn bytes_equal(a []u8, b []u8) bool {
	if a.len != b.len {
		return false
	}
	for i in 0 .. a.len {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

fn compare_bytes_lex(a []u8, b []u8) int {
	min_len := if a.len < b.len { a.len } else { b.len }
	for i in 0 .. min_len {
		if a[i] < b[i] {
			return -1
		}
		if a[i] > b[i] {
			return 1
		}
	}
	if a.len < b.len {
		return -1
	}
	if a.len > b.len {
		return 1
	}
	return 0
}

fn hash_bytes(b []u8) u64 {
	mut h := u64(14695981039346656037)
	for byte_val in b {
		h ^= u64(byte_val)
		h *= u64(1099511628211)
	}
	return h
}

// Snapshot is an opaque pinned timestamp handle bound to one MvccStore instance.
pub struct Snapshot {
	sid     u64
	snap_id u64
	ts      u64
	valid   bool
}

// read_ts returns the transactional commit timestamp pinned by s.
pub fn (s Snapshot) read_ts() u64 {
	return s.ts
}

// store_id returns the originating MvccStore identifier.
pub fn (s Snapshot) store_id() u64 {
	return s.sid
}

// is_valid reports whether s is a valid active snapshot token.
pub fn (s Snapshot) is_valid() bool {
	return s.valid && s.sid > 0
}

// VersionMeta carries non-owning metadata for a single version record.
pub struct VersionMeta {
pub:
	tx_id     u64
	create_ts u64
	deleted   bool
	state     VersionState
}

// Version is a single-owner versioned value record; call destroy() idempotently under -gc none.
pub struct Version {
mut:
	tx_id_val   u64
	ts_val      u64
	del         bool
	st          VersionState
	val         []u8
	initialized bool
}

// new_version constructs a validated Version, rejecting .unset state or inconsistent commit_ts.
pub fn new_version(tx_id u64, create_ts u64, deleted bool, state VersionState, value []u8) !Version {
	if tx_id == 0 || state == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid version metadata')
	}
	if state == .committed && create_ts == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'committed version requires create_ts > 0')
	}
	owned_val := if deleted { []u8{} } else { clone_bytes(value) }
	return Version{
		tx_id_val:   tx_id
		ts_val:      create_ts
		del:         deleted
		st:          state
		val:         owned_val
		initialized: true
	}
}

// meta returns the non-owning VersionMeta of v.
pub fn (v &Version) meta() VersionMeta {
	return VersionMeta{
		tx_id:     v.tx_id_val
		create_ts: v.ts_val
		deleted:   v.del
		state:     v.st
	}
}

// value_view returns a non-owning view of v's value bytes.
pub fn (v &Version) value_view() []u8 {
	if !v.initialized || v.del {
		return []u8{}
	}
	return v.val
}

// visible_at reports whether v is visible to snap (committed and 0 < create_ts <= snap.read_ts).
pub fn (v &Version) visible_at(snap Snapshot) bool {
	return v.initialized && snap.is_valid() && v.st == .committed && v.ts_val > 0
		&& v.ts_val <= snap.ts
}

// destroy frees v's owned value bytes idempotently under -gc none.
pub fn (mut v Version) destroy() {
	if !v.initialized {
		return
	}
	v.initialized = false
	if v.val.cap > 0 {
		unsafe { v.val.free() }
	}
	v.val = []u8{}
}

// VersionChain holds committed versions for one key in strictly descending commit_ts order.
// Single owner; call destroy() idempotently under -gc none.
pub struct VersionChain {
mut:
	versions    []Version
	max_vers    int
	initialized bool
}

// new_version_chain constructs a bounded VersionChain.
pub fn new_version_chain(max_versions int) !VersionChain {
	if max_versions <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_versions must be positive')
	}
	init_cap := if max_versions < 8 { max_versions } else { 8 }
	return VersionChain{
		versions:    []Version{cap: init_cap}
		max_vers:    max_versions
		initialized: true
	}
}

fn (mut c VersionChain) insert_at(idx int, v Version) {
	if c.versions.len < c.versions.cap {
		c.versions << Version{}
		mut i := c.versions.len - 1
		for i > idx {
			c.versions[i] = c.versions[i - 1]
			i--
		}
		c.versions[idx] = v
		return
	}
	mut new_cap := if c.versions.cap == 0 { 4 } else { c.versions.cap * 2 }
	if new_cap > c.max_vers {
		new_cap = c.max_vers
	}
	if new_cap < c.versions.len + 1 {
		new_cap = c.versions.len + 1
	}
	mut next_arr := []Version{len: c.versions.len + 1, cap: new_cap}
	for i in 0 .. idx {
		next_arr[i] = c.versions[i]
	}
	next_arr[idx] = v
	for i in idx .. c.versions.len {
		next_arr[i + 1] = c.versions[i]
	}
	if c.versions.cap > 0 {
		unsafe { c.versions.free() }
	}
	c.versions = next_arr
}

// prepend_committed inserts a new committed version with strictly greater commit_ts.
pub fn (mut c VersionChain) prepend_committed(tx_id u64, commit_ts u64, deleted bool, value []u8) ! {
	if !c.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'version chain is uninitialized')
	}
	if tx_id == 0 || commit_ts == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid commit metadata')
	}
	if commit_ts <= c.latest_commit_ts() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'commit_ts must be strictly greater than latest')
	}
	if c.versions.len >= c.max_vers {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_versions_per_key exceeded')
	}
	v := new_version(tx_id, commit_ts, deleted, .committed, value)!
	c.insert_at(0, v)
}

fn (mut c VersionChain) insert_ordered_committed(tx_id u64, commit_ts u64, deleted bool, value []u8) ! {
	if !c.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'version chain is uninitialized')
	}
	if tx_id == 0 || commit_ts == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid commit metadata')
	}
	mut idx := 0
	for idx < c.versions.len {
		if c.versions[idx].ts_val == commit_ts {
			return errors.new_literal(err_invalid_config, .invalid_input, 'duplicate commit_ts in version chain')
		}
		if c.versions[idx].ts_val < commit_ts {
			break
		}
		idx++
	}
	if c.versions.len >= c.max_vers {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_versions_per_key exceeded')
	}
	v := new_version(tx_id, commit_ts, deleted, .committed, value)!
	c.insert_at(idx, v)
}

// read returns a borrowed view of the newest committed value visible at ts, or none if absent/deleted.
pub fn (c &VersionChain) read(ts u64) ?[]u8 {
	if !c.initialized || ts == 0 {
		return none
	}
	for i in 0 .. c.versions.len {
		if c.versions[i].ts_val <= ts {
			if c.versions[i].del || c.versions[i].st != .committed {
				return none
			}
			return c.versions[i].val
		}
	}
	return none
}

// read_version returns metadata of the newest committed version (including tombstones) at ts.
pub fn (c &VersionChain) read_version(ts u64) ?VersionMeta {
	if !c.initialized || ts == 0 {
		return none
	}
	for i in 0 .. c.versions.len {
		if c.versions[i].ts_val <= ts && c.versions[i].st == .committed {
			return c.versions[i].meta()
		}
	}
	return none
}

// latest_commit_ts returns the highest commit timestamp in the chain (0 if empty).
pub fn (c &VersionChain) latest_commit_ts() u64 {
	if !c.initialized || c.versions.len == 0 {
		return 0
	}
	return c.versions[0].ts_val
}

// len returns the number of retained versions in the chain.
pub fn (c &VersionChain) len() int {
	if !c.initialized {
		return 0
	}
	return c.versions.len
}

// destroy frees all versions in the chain idempotently under -gc none.
pub fn (mut c VersionChain) destroy() {
	if !c.initialized {
		return
	}
	c.initialized = false
	for i in 0 .. c.versions.len {
		c.versions[i].destroy()
	}
	if c.versions.cap > 0 {
		unsafe { c.versions.free() }
	}
	c.versions = []Version{}
}

// MvccConfig configures explicit capacities and conflict policy for an MvccStore.
pub struct MvccConfig {
pub:
	max_keys             int
	max_versions_per_key int
	max_active_snapshots int
	max_active_txs       int
	conflict_policy      ConflictPolicy
}

// validate verifies that all MvccConfig bounds and policies are explicitly set.
pub fn (c MvccConfig) validate() ! {
	if c.conflict_policy == .unset || c.max_keys <= 0 || c.max_versions_per_key <= 0
		|| c.max_active_snapshots <= 0 || c.max_active_txs <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid mvcc config')
	}
}

// MvccReadResult owns a value snapshot cloned safely under the MvccStore lock.
// Single owner; call destroy() idempotently under -gc none.
pub struct MvccReadResult {
mut:
	found       bool
	ts          u64
	val         []u8
	initialized bool
}

// is_found reports whether a visible live version was found.
pub fn (r &MvccReadResult) is_found() bool {
	return r.initialized && r.found
}

// commit_ts returns the commit timestamp of the visible version (0 when absent).
pub fn (r &MvccReadResult) commit_ts() u64 {
	return r.ts
}

// value_view returns a non-owning view of the cloned value bytes.
pub fn (r &MvccReadResult) value_view() []u8 {
	if !r.initialized || !r.found {
		return []u8{}
	}
	return r.val
}

// destroy frees owned value bytes idempotently under -gc none.
pub fn (mut r MvccReadResult) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	r.found = false
	if r.val.cap > 0 {
		unsafe { r.val.free() }
	}
	r.val = []u8{}
}

// MvccEntry owns one key/value pair returned by ordered snapshot/transaction range scans.
pub struct MvccEntry {
mut:
	key         []u8
	val         []u8
	ts          u64
	initialized bool
}

// key_view returns a non-owning view of e's key bytes.
pub fn (e &MvccEntry) key_view() []u8 {
	if !e.initialized {
		return []u8{}
	}
	return e.key
}

// value_view returns a non-owning view of e's value bytes.
pub fn (e &MvccEntry) value_view() []u8 {
	if !e.initialized {
		return []u8{}
	}
	return e.val
}

// commit_ts returns the commit timestamp of e (0 for uncommitted read-your-own-writes).
pub fn (e &MvccEntry) commit_ts() u64 {
	return e.ts
}

// destroy frees owned key and value buffers idempotently under -gc none.
pub fn (mut e MvccEntry) destroy() {
	if !e.initialized {
		return
	}
	e.initialized = false
	if e.key.cap > 0 {
		unsafe { e.key.free() }
	}
	if e.val.cap > 0 {
		unsafe { e.val.free() }
	}
	e.key = []u8{}
	e.val = []u8{}
}

// ScanResult owns a bounded ascending slice of MvccEntry values; call destroy() under -gc none.
pub struct ScanResult {
mut:
	entries     []MvccEntry
	initialized bool
}

// len returns the number of entries in r.
pub fn (r &ScanResult) len() int {
	if !r.initialized {
		return 0
	}
	return r.entries.len
}

// at returns a non-owning reference to entry i, or fails with err_invalid_config if out of bounds.
pub fn (r &ScanResult) at(i int) !&MvccEntry {
	if !r.initialized || i < 0 || i >= r.entries.len {
		return errors.new_literal(err_invalid_config, .invalid_input, 'scan entry index out of bounds')
	}
	return &r.entries[i]
}

// destroy frees every owned entry and backing slice idempotently under -gc none.
pub fn (mut r ScanResult) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	for i in 0 .. r.entries.len {
		r.entries[i].destroy()
	}
	if r.entries.cap > 0 {
		unsafe { r.entries.free() }
	}
	r.entries = []MvccEntry{}
}

// VacuumReport summarizes horizon clamping and reclaimed version counts from MvccStore.vacuum.
pub struct VacuumReport {
pub:
	requested_horizon  u64
	effective_horizon  u64
	reclaimed_versions u64
	remaining_versions u64
	active_pins        int
}

struct PinEntry {
	id u64
	ts u64
}

struct PendingPrep {
	prep_id u64
	cts     u64
}

fn append_pending_prep(mut preps []PendingPrep, item PendingPrep) {
	if preps.len < preps.cap {
		preps << item
		return
	}
	new_cap := if preps.cap == 0 { 4 } else { preps.cap * 2 }
	mut next_arr := []PendingPrep{len: preps.len + 1, cap: new_cap}
	for i in 0 .. preps.len {
		next_arr[i] = preps[i]
	}
	next_arr[preps.len] = item
	if preps.cap > 0 {
		unsafe { preps.free() }
	}
	unsafe {
		preps = next_arr
	}
}

fn remove_pending_prep(mut preps []PendingPrep, prep_id u64) bool {
	for i in 0 .. preps.len {
		if preps[i].prep_id == prep_id {
			preps[i] = preps[preps.len - 1]
			preps.trim(preps.len - 1)
			return true
		}
	}
	return false
}

struct StagedWrite {
mut:
	key         []u8
	val         []u8
	deleted     bool
	baseline_ts u64
}

fn (mut w StagedWrite) destroy() {
	if w.key.cap > 0 {
		unsafe { w.key.free() }
	}
	if w.val.cap > 0 {
		unsafe { w.val.free() }
	}
	w.key = []u8{}
	w.val = []u8{}
}

fn free_staged_writes(mut writes []StagedWrite) {
	for i in 0 .. writes.len {
		writes[i].destroy()
	}
	if writes.cap > 0 {
		unsafe { writes.free() }
	}
	writes = []StagedWrite{}
}

fn append_staged_write(mut writes []StagedWrite, item StagedWrite) {
	if writes.len < writes.cap {
		writes << item
		return
	}
	new_cap := if writes.cap == 0 { 4 } else { writes.cap * 2 }
	mut next_arr := []StagedWrite{len: writes.len + 1, cap: new_cap}
	for i in 0 .. writes.len {
		next_arr[i] = writes[i]
	}
	next_arr[writes.len] = item
	if writes.cap > 0 {
		unsafe { writes.free() }
	}
	unsafe {
		writes = next_arr
	}
}

@[heap]
struct KeyRecord {
mut:
	key               []u8
	hash              u64
	chain             VersionChain
	locked_by_prep    u64
	last_tombstone_ts u64
	alive             bool
}

fn (mut kr KeyRecord) destroy_record() {
	if kr.key.cap > 0 {
		unsafe { kr.key.free() }
	}
	kr.key = []u8{}
	kr.chain.destroy()
	kr.alive = false
	kr.locked_by_prep = 0
	kr.last_tombstone_ts = 0
}

const bucket_empty = -1
const bucket_tombstone = -2

@[heap]
struct MvccState {
mut:
	mtx               &sync.Mutex = unsafe { nil }
	sid               u64
	cfg               MvccConfig
	visible_ts        u64
	max_published_ts  u64
	max_assigned_ts   u64
	next_tx_id        u64 = 1
	next_snap_id      u64 = 1
	next_prep_id      u64 = 1
	records           []&KeyRecord
	free_slots        []int
	live_key_count    int
	buckets           []int
	bucket_used       int
	snap_pins         []PinEntry
	tx_pins           []PinEntry
	pending_preps     []PendingPrep
	recovery_pins     []PinEntry
	recovery_epochs   map[u64]RecoveryEpoch
	next_recovery_id  u64 = 1
	compacted_horizon u64
	closed            bool
	ref_count         u64
}

fn recompute_visible_ts(mut st MvccState) {
	if st.pending_preps.len == 0 {
		st.visible_ts = st.max_published_ts
		return
	}
	mut min_p := max_u64
	for i in 0 .. st.pending_preps.len {
		if st.pending_preps[i].cts < min_p {
			min_p = st.pending_preps[i].cts
		}
	}
	cand := if min_p > 0 { min_p - 1 } else { u64(0) }
	st.visible_ts = if cand < st.max_published_ts { cand } else { st.max_published_ts }
}

fn release_mvcc_state(st_in &MvccState) {
	if st_in == unsafe { nil } {
		return
	}
	mut st := unsafe { st_in }
	st.mtx.lock()
	st.ref_count--
	should_free := st.ref_count == 0
	st.mtx.unlock()
	if !should_free {
		return
	}
	st.mtx.destroy()
	unsafe { free(st.mtx) }
	for i in 0 .. st.records.len {
		if st.records[i] != unsafe { nil } {
			mut rec := st.records[i]
			rec.destroy_record()
			unsafe { free(rec) }
		}
	}
	if st.records.cap > 0 {
		unsafe { st.records.free() }
	}
	if st.free_slots.cap > 0 {
		unsafe { st.free_slots.free() }
	}
	if st.buckets.cap > 0 {
		unsafe { st.buckets.free() }
	}
	if st.snap_pins.cap > 0 {
		unsafe { st.snap_pins.free() }
	}
	if st.tx_pins.cap > 0 {
		unsafe { st.tx_pins.free() }
	}
	if st.pending_preps.cap > 0 {
		unsafe { st.pending_preps.free() }
	}
	for _, mut epoch in st.recovery_epochs {
		epoch.destroy()
	}
	unsafe { st.recovery_epochs.free() }
	if st.recovery_pins.cap > 0 {
		unsafe { st.recovery_pins.free() }
	}
	unsafe { free(st) }
}

fn (st &MvccState) find_key_idx(key []u8) int {
	if st.buckets.len == 0 {
		return -1
	}
	h := hash_bytes(key)
	mask := st.buckets.len - 1
	mut pos := int(h & u64(mask))
	for _ in 0 .. st.buckets.len {
		slot := st.buckets[pos]
		if slot == bucket_empty {
			return -1
		}
		if slot >= 0 {
			rec := st.records[slot]
			if rec != unsafe { nil } && rec.alive && rec.hash == h && bytes_equal(rec.key, key) {
				return slot
			}
		}
		pos = (pos + 1) & mask
	}
	return -1
}

fn (mut st MvccState) rehash_buckets(new_cap int) {
	mut next_buckets := []int{len: new_cap, cap: new_cap, init: bucket_empty}
	mask := new_cap - 1
	mut used := 0
	for i in 0 .. st.records.len {
		rec := st.records[i]
		if rec != unsafe { nil } && rec.alive {
			mut pos := int(rec.hash & u64(mask))
			for next_buckets[pos] != bucket_empty {
				pos = (pos + 1) & mask
			}
			next_buckets[pos] = i
			used++
		}
	}
	if st.buckets.cap > 0 {
		unsafe { st.buckets.free() }
	}
	st.buckets = next_buckets
	st.bucket_used = used
}

fn (mut st MvccState) insert_bucket(rec_idx int, h u64) {
	if st.buckets.len == 0 || (st.bucket_used + 1) * 2 >= st.buckets.len {
		mut next_cap := if st.buckets.len == 0 { 16 } else { st.buckets.len * 2 }
		if st.live_key_count * 4 < st.buckets.len && st.buckets.len >= 16 {
			next_cap = st.buckets.len
		}
		st.rehash_buckets(next_cap)
	}
	mask := st.buckets.len - 1
	mut pos := int(h & u64(mask))
	for st.buckets[pos] >= 0 {
		pos = (pos + 1) & mask
	}
	if st.buckets[pos] == bucket_empty {
		st.bucket_used++
	}
	st.buckets[pos] = rec_idx
}

fn (mut st MvccState) remove_bucket(key []u8, h u64) {
	if st.buckets.len == 0 {
		return
	}
	mask := st.buckets.len - 1
	mut pos := int(h & u64(mask))
	for _ in 0 .. st.buckets.len {
		slot := st.buckets[pos]
		if slot == bucket_empty {
			return
		}
		if slot >= 0 {
			rec := st.records[slot]
			if rec != unsafe { nil } && rec.hash == h && bytes_equal(rec.key, key) {
				st.buckets[pos] = bucket_tombstone
				return
			}
		}
		pos = (pos + 1) & mask
	}
}

fn (mut st MvccState) get_or_create_record(key []u8) !&KeyRecord {
	existing := st.find_key_idx(key)
	if existing >= 0 {
		return st.records[existing]
	}
	if st.live_key_count >= st.cfg.max_keys {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_keys exceeded')
	}
	chain := new_version_chain(st.cfg.max_versions_per_key)!
	h := hash_bytes(key)
	mut rec := &KeyRecord{
		key:               clone_bytes(key)
		hash:              h
		chain:             chain
		locked_by_prep:    0
		last_tombstone_ts: 0
		alive:             true
	}
	mut rec_idx := -1
	if st.free_slots.len > 0 {
		rec_idx = st.free_slots[st.free_slots.len - 1]
		st.free_slots.trim(st.free_slots.len - 1)
		st.records[rec_idx] = rec
	} else {
		if st.records.len < st.records.cap {
			rec_idx = st.records.len
			st.records << rec
		} else {
			mut new_cap := if st.records.cap == 0 { 16 } else { st.records.cap * 2 }
			if new_cap > st.cfg.max_keys {
				new_cap = st.cfg.max_keys
			}
			if new_cap < st.records.len + 1 {
				new_cap = st.records.len + 1
			}
			mut next_recs := []&KeyRecord{cap: new_cap}
			for i in 0 .. st.records.len {
				next_recs << st.records[i]
			}
			rec_idx = st.records.len
			next_recs << rec
			if st.records.cap > 0 {
				unsafe { st.records.free() }
			}
			unsafe {
				st.records = next_recs
			}
		}
	}
	st.live_key_count++
	st.insert_bucket(rec_idx, h)
	return rec
}

fn (mut st MvccState) reclaim_record_slot(rec_idx int) {
	mut rec := st.records[rec_idx]
	if rec == unsafe { nil } || !rec.alive {
		return
	}
	st.remove_bucket(rec.key, rec.hash)
	rec.destroy_record()
	unsafe { free(rec) }
	st.records[rec_idx] = unsafe { nil }
	st.live_key_count--
	if st.free_slots.len < st.free_slots.cap {
		st.free_slots << rec_idx
	} else {
		new_cap := if st.free_slots.cap == 0 { 16 } else { st.free_slots.cap * 2 }
		mut next_free := []int{len: st.free_slots.len + 1, cap: new_cap}
		for i in 0 .. st.free_slots.len {
			next_free[i] = st.free_slots[i]
		}
		next_free[st.free_slots.len] = rec_idx
		if st.free_slots.cap > 0 {
			unsafe { st.free_slots.free() }
		}
		unsafe {
			st.free_slots = next_free
		}
	}
}

fn remove_pin_by_id(mut pins []PinEntry, id u64) bool {
	for i in 0 .. pins.len {
		if pins[i].id == id {
			pins[i] = pins[pins.len - 1]
			pins.trim(pins.len - 1)
			return true
		}
	}
	return false
}

fn has_pin_id(pins []PinEntry, id u64) bool {
	for i in 0 .. pins.len {
		if pins[i].id == id {
			return true
		}
	}
	return false
}

fn (mut st MvccState) abort_prepared_locked(prep_id u64, pin_id u64, writes []StagedWrite) {
	for i in 0 .. writes.len {
		idx := st.find_key_idx(writes[i].key)
		if idx >= 0 {
			mut rec := st.records[idx]
			if rec.locked_by_prep == prep_id {
				rec.locked_by_prep = 0
				if rec.chain.len() == 0 && rec.last_tombstone_ts == 0 {
					st.reclaim_record_slot(idx)
				}
			}
		}
	}
	remove_pin_by_id(mut st.tx_pins, pin_id)
	remove_pending_prep(mut st.pending_preps, prep_id)
	recompute_visible_ts(mut st)
}

// PreparedCommit holds validated, key-locked, quota-reserved MVCC updates awaiting durable WAL
// confirmation before non-failing publish_prepared() (or atomic abort_prepared()).
// Single owner; call publish_prepared(), abort_prepared(), or destroy() idempotently.
pub struct PreparedCommit {
mut:
	state       &MvccState = unsafe { nil }
	sid         u64
	prep_id     u64
	tx_id       u64
	pin_id      u64
	cts         u64
	writes      []StagedWrite
	active      bool
	initialized bool
}

// commit_ts returns the reserved monotonic commit timestamp of p.
pub fn (p &PreparedCommit) commit_ts() u64 {
	return p.cts
}

// is_active reports whether p is still pending publication or abort.
pub fn (p &PreparedCommit) is_active() bool {
	return p.initialized && p.active
}

// destroy aborts any unpublished reservation and releases its store ref idempotently.
pub fn (mut p PreparedCommit) destroy() {
	if !p.initialized {
		return
	}
	if p.active && p.state != unsafe { nil } {
		mut st := p.state
		st.mtx.lock()
		st.abort_prepared_locked(p.prep_id, p.pin_id, p.writes)
		st.mtx.unlock()
		p.active = false
	}
	free_staged_writes(mut p.writes)
	p.initialized = false
	release_mvcc_state(p.state)
	p.state = unsafe { nil }
}

// MvccTx represents one active single-threaded MVCC transaction and its staged write set.
// Retains a ref-counted handle to MvccStore state so destroy() always unpins even if caller
// omits explicit rollback() or closes the store first.
pub struct MvccTx {
mut:
	state       &MvccState = unsafe { nil }
	sid         u64
	id_val      u64
	pin_id      u64
	rts         u64
	iso         IsolationLevel
	writes      []StagedWrite
	active      bool
	initialized bool
}

// tx_id returns the transaction's monotonic identifier.
pub fn (tx &MvccTx) tx_id() u64 {
	return tx.id_val
}

// read_ts returns the transaction's initial pinned snapshot timestamp / SI conflict baseline.
pub fn (tx &MvccTx) read_ts() u64 {
	return tx.rts
}

// isolation returns the transaction's IsolationLevel.
pub fn (tx &MvccTx) isolation() IsolationLevel {
	return tx.iso
}

// is_active reports whether tx has neither committed nor rolled back.
pub fn (tx &MvccTx) is_active() bool {
	return tx.initialized && tx.active
}

// destroy unpins tx from its store registry if still active and frees staged buffers idempotently.
pub fn (mut tx MvccTx) destroy() {
	if !tx.initialized {
		return
	}
	if tx.active && tx.state != unsafe { nil } {
		mut st := tx.state
		st.mtx.lock()
		remove_pin_by_id(mut st.tx_pins, tx.pin_id)
		st.mtx.unlock()
		tx.active = false
	}
	free_staged_writes(mut tx.writes)
	tx.initialized = false
	release_mvcc_state(tx.state)
	tx.state = unsafe { nil }
}

// MvccStore is a thread-safe ref-counted multi-version transactional key-value coordinator.
// Call destroy() on every handle under -gc none.
pub struct MvccStore {
mut:
	state       &MvccState = unsafe { nil }
	sid         u64
	initialized bool
}

// new_mvcc_store constructs a validated MvccStore.
pub fn new_mvcc_store(cfg MvccConfig) !MvccStore {
	cfg.validate()!
	sid := next_store_id()!
	init_rec_cap := if cfg.max_keys < 16 { cfg.max_keys } else { 16 }
	mut st := &MvccState{
		mtx:              sync.new_mutex()
		sid:              sid
		cfg:              cfg
		visible_ts:       0
		max_published_ts: 0
		max_assigned_ts:  0
		next_tx_id:       1
		next_snap_id:     1
		next_prep_id:     1
		records:          []&KeyRecord{cap: init_rec_cap}
		free_slots:       []int{cap: 16}
		live_key_count:   0
		buckets:          []int{len: 16, cap: 16, init: bucket_empty}
		bucket_used:      0
		snap_pins:        []PinEntry{cap: cfg.max_active_snapshots}
		tx_pins:          []PinEntry{cap: cfg.max_active_txs}
		pending_preps:    []PendingPrep{cap: cfg.max_active_txs}
		closed:           false
		ref_count:        1
	}
	return MvccStore{
		state:       st
		sid:         sid
		initialized: true
	}
}

// clone_handle acquires a thread-safe ref-counted handle to the same MvccStore.
pub fn (mut s MvccStore) clone_handle() !MvccStore {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	if st.closed {
		st.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	st.ref_count++
	st.mtx.unlock()
	return MvccStore{
		state:       st
		sid:         s.sid
		initialized: true
	}
}

// store_id returns the process-unique identifier of this MvccStore.
pub fn (s &MvccStore) store_id() u64 {
	return s.sid
}

// current_ts returns the latest visible commit timestamp.
pub fn (s &MvccStore) current_ts() u64 {
	if !s.initialized || s.state == unsafe { nil } {
		return 0
	}
	mut st := s.state
	st.mtx.lock()
	ts := st.visible_ts
	st.mtx.unlock()
	return ts
}

// active_pin_count returns the number of pinned snapshots, transactions, and recovery epochs.
pub fn (s &MvccStore) active_pin_count() int {
	if !s.initialized || s.state == unsafe { nil } {
		return 0
	}
	mut st := s.state
	st.mtx.lock()
	cnt := st.snap_pins.len + st.tx_pins.len + st.recovery_pins.len
	st.mtx.unlock()
	return cnt
}

// oldest_active_pin returns the minimum timestamp across snapshot, transaction, and recovery pins,
// or none when zero pins are active (explicitly distinguishing 0 pins from a pin at ts == 0).
pub fn (s &MvccStore) oldest_active_pin() ?u64 {
	if !s.initialized || s.state == unsafe { nil } {
		return none
	}
	mut st := s.state
	st.mtx.lock()
	if st.snap_pins.len == 0 && st.tx_pins.len == 0 && st.pending_preps.len == 0
		&& st.recovery_pins.len == 0 {
		st.mtx.unlock()
		return none
	}
	mut min_ts := max_u64
	for i in 0 .. st.snap_pins.len {
		if st.snap_pins[i].ts < min_ts {
			min_ts = st.snap_pins[i].ts
		}
	}
	for i in 0 .. st.tx_pins.len {
		if st.tx_pins[i].ts < min_ts {
			min_ts = st.tx_pins[i].ts
		}
	}
	for i in 0 .. st.pending_preps.len {
		p := if st.pending_preps[i].cts > 0 { st.pending_preps[i].cts - 1 } else { u64(0) }
		if p < min_ts {
			min_ts = p
		}
	}
	for pin in st.recovery_pins {
		if pin.ts < min_ts {
			min_ts = pin.ts
		}
	}
	st.mtx.unlock()
	return min_ts
}

// advance_ts advances the store's timestamp floor to at least min_ts without writing any key.
pub fn (mut s MvccStore) advance_ts(min_ts u64) ! {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if min_ts > st.max_assigned_ts {
		st.max_assigned_ts = min_ts
	}
	if min_ts > st.max_published_ts {
		st.max_published_ts = min_ts
	}
	recompute_visible_ts(mut st)
}

// restore_committed seeds a recovered committed key version at commit_ts (for crash reopen),
// advancing current_ts to at least commit_ts.
pub fn (mut s MvccStore) restore_committed(key []u8, value []u8, commit_ts u64, deleted bool) ! {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if commit_ts == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'commit_ts must be positive')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	for pin in st.recovery_pins {
		if commit_ts <= pin.ts {
			return errors.new_literal(err_invalid_horizon, .conflict, 'restore would rewrite a pinned recovery epoch')
		}
	}
	mut rec := st.get_or_create_record(key)!
	rec.chain.insert_ordered_committed(1, commit_ts, deleted, value)!
	if deleted && commit_ts > rec.last_tombstone_ts {
		rec.last_tombstone_ts = commit_ts
	}
	if commit_ts > st.max_assigned_ts {
		st.max_assigned_ts = commit_ts
	}
	if commit_ts > st.max_published_ts {
		st.max_published_ts = commit_ts
	}
	recompute_visible_ts(mut st)
}

// snapshot pins the current commit timestamp until close_snapshot is called.
pub fn (mut s MvccStore) snapshot() !Snapshot {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if st.snap_pins.len >= st.cfg.max_active_snapshots {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_active_snapshots exceeded')
	}
	if st.next_snap_id == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'snapshot id overflow')
	}
	snap_id := st.next_snap_id
	st.next_snap_id++
	ts := st.visible_ts
	st.snap_pins << PinEntry{
		id: snap_id
		ts: ts
	}
	return Snapshot{
		sid:     st.sid
		snap_id: snap_id
		ts:      ts
		valid:   true
	}
}

// close_snapshot unpins snap idempotently, rejecting cross-store snapshots.
pub fn (mut s MvccStore) close_snapshot(mut snap Snapshot) ! {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	if snap.sid == 0 || snap.sid != s.sid {
		return errors.new_literal(err_invalid_snapshot, .invalid_input, 'invalid or cross-store snapshot')
	}
	if !snap.valid {
		return
	}
	mut st := s.state
	st.mtx.lock()
	remove_pin_by_id(mut st.snap_pins, snap.snap_id)
	st.mtx.unlock()
	snap = Snapshot{
		sid:     snap.sid
		snap_id: snap.snap_id
		ts:      snap.ts
		valid:   false
	}
}

// get_at reads key as of pinned snap, cloning visible bytes safely under lock.
pub fn (mut s MvccStore) get_at(snap Snapshot, key []u8) !MvccReadResult {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if !snap.is_valid() || snap.sid != s.sid {
		return errors.new_literal(err_invalid_snapshot, .invalid_input, 'invalid or cross-store snapshot')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if !has_pin_id(st.snap_pins, snap.snap_id) {
		return errors.new_literal(err_invalid_snapshot, .invalid_input, 'snapshot is closed')
	}
	if snap.ts == 0 {
		return MvccReadResult{
			found:       false
			ts:          0
			val:         []u8{}
			initialized: true
		}
	}
	idx := st.find_key_idx(key)
	if idx < 0 {
		return MvccReadResult{
			found:       false
			ts:          0
			val:         []u8{}
			initialized: true
		}
	}
	rec := st.records[idx]
	if meta := rec.chain.read_version(snap.ts) {
		if !meta.deleted {
			val_view := rec.chain.read(snap.ts) or { []u8{} }
			return MvccReadResult{
				found:       true
				ts:          meta.create_ts
				val:         clone_bytes(val_view)
				initialized: true
			}
		}
	}
	return MvccReadResult{
		found:       false
		ts:          0
		val:         []u8{}
		initialized: true
	}
}

fn validate_scan_bounds(start_mode ScanBoundMode, start_key []u8, end_mode ScanBoundMode, end_key []u8, max_rows int) ! {
	if start_mode == .unset || end_mode == .unset || max_rows <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid scan bounds or max_rows')
	}
	if (start_mode == .inclusive || start_mode == .exclusive) && start_key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'scan start_key must not be empty')
	}
	if (end_mode == .inclusive || end_mode == .exclusive) && end_key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'scan end_key must not be empty')
	}
	if start_mode != .unbounded && end_mode != .unbounded {
		cmp := compare_bytes_lex(start_key, end_key)
		if cmp > 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'scan start_key exceeds end_key')
		}
	}
}

fn key_in_scan_bounds(key []u8, start_mode ScanBoundMode, start_key []u8, end_mode ScanBoundMode, end_key []u8) bool {
	if start_mode == .inclusive && compare_bytes_lex(key, start_key) < 0 {
		return false
	}
	if start_mode == .exclusive && compare_bytes_lex(key, start_key) <= 0 {
		return false
	}
	if end_mode == .inclusive && compare_bytes_lex(key, end_key) > 0 {
		return false
	}
	if end_mode == .exclusive && compare_bytes_lex(key, end_key) >= 0 {
		return false
	}
	return true
}

fn sort_scan_entries(mut entries []MvccEntry) {
	// Insertion sort / simple in-place sort; entries.len <= max_rows.
	for i := 1; i < entries.len; i++ {
		mut j := i
		for j > 0 && compare_bytes_lex(entries[j - 1].key, entries[j].key) > 0 {
			tmp := entries[j - 1]
			entries[j - 1] = entries[j]
			entries[j] = tmp
			j--
		}
	}
}

// scan_at returns up to max_rows ascending committed entries visible at snap within [start, end].
pub fn (mut s MvccStore) scan_at(snap Snapshot, start_mode ScanBoundMode, start_key []u8, end_mode ScanBoundMode, end_key []u8, max_rows int) !ScanResult {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	validate_scan_bounds(start_mode, start_key, end_mode, end_key, max_rows)!
	if !snap.is_valid() || snap.sid != s.sid {
		return errors.new_literal(err_invalid_snapshot, .invalid_input, 'invalid or cross-store snapshot')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if !has_pin_id(st.snap_pins, snap.snap_id) {
		return errors.new_literal(err_invalid_snapshot, .invalid_input, 'snapshot is closed')
	}
	if snap.ts == 0 {
		return ScanResult{
			entries:     []MvccEntry{}
			initialized: true
		}
	}
	init_cap := if max_rows < 64 { max_rows } else { 64 }
	mut entries := []MvccEntry{cap: init_cap}
	for i in 0 .. st.records.len {
		rec := st.records[i]
		if rec == unsafe { nil } || !rec.alive {
			continue
		}
		if !key_in_scan_bounds(rec.key, start_mode, start_key, end_mode, end_key) {
			continue
		}
		if meta := rec.chain.read_version(snap.ts) {
			if !meta.deleted {
				if entries.len >= max_rows {
					for k in 0 .. entries.len {
						entries[k].destroy()
					}
					if entries.cap > 0 {
						unsafe { entries.free() }
					}
					return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'scan max_rows exceeded')
				}
				val_view := rec.chain.read(snap.ts) or { []u8{} }
				entry := MvccEntry{
					key:         clone_bytes(rec.key)
					val:         clone_bytes(val_view)
					ts:          meta.create_ts
					initialized: true
				}
				if entries.len < entries.cap {
					entries << entry
				} else {
					new_cap := if entries.cap == 0 { 16 } else { entries.cap * 2 }
					capped := if new_cap > max_rows { max_rows } else { new_cap }
					mut next_entries := []MvccEntry{len: entries.len + 1, cap: capped}
					for k in 0 .. entries.len {
						next_entries[k] = entries[k]
					}
					next_entries[entries.len] = entry
					if entries.cap > 0 {
						unsafe { entries.free() }
					}
					unsafe {
						entries = next_entries
					}
				}
			}
		}
	}
	sort_scan_entries(mut entries)
	return ScanResult{
		entries:     entries
		initialized: true
	}
}

// begin starts a new MvccTx at the explicitly requested IsolationLevel.
pub fn (mut s MvccStore) begin(isolation IsolationLevel) !MvccTx {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	if isolation == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'isolation level must not be unset')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if st.tx_pins.len >= st.cfg.max_active_txs {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_active_txs exceeded')
	}
	if st.next_tx_id == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'tx id overflow')
	}
	tx_id := st.next_tx_id
	st.next_tx_id++
	rts := st.visible_ts
	st.tx_pins << PinEntry{
		id: tx_id
		ts: rts
	}
	st.ref_count++
	return MvccTx{
		state:       st
		sid:         st.sid
		id_val:      tx_id
		pin_id:      tx_id
		rts:         rts
		iso:         isolation
		writes:      []StagedWrite{cap: 4}
		active:      true
		initialized: true
	}
}

// tx_get reads key within tx (read-your-own-writes first; then snapshot_ts under SI or
// latest committed version under read_committed).
pub fn (mut s MvccStore) tx_get(mut tx MvccTx, key []u8) !MvccReadResult {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if tx.sid != s.sid || !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	for i in 0 .. tx.writes.len {
		if bytes_equal(tx.writes[i].key, key) {
			if tx.writes[i].deleted {
				return MvccReadResult{
					found:       false
					ts:          0
					val:         []u8{}
					initialized: true
				}
			}
			return MvccReadResult{
				found:       true
				ts:          0
				val:         clone_bytes(tx.writes[i].val)
				initialized: true
			}
		}
	}
	read_ts := if tx.iso == .read_committed { st.visible_ts } else { tx.rts }
	if read_ts == 0 {
		return MvccReadResult{
			found:       false
			ts:          0
			val:         []u8{}
			initialized: true
		}
	}
	idx := st.find_key_idx(key)
	if idx < 0 {
		return MvccReadResult{
			found:       false
			ts:          0
			val:         []u8{}
			initialized: true
		}
	}
	rec := st.records[idx]
	if meta := rec.chain.read_version(read_ts) {
		if !meta.deleted {
			val_view := rec.chain.read(read_ts) or { []u8{} }
			return MvccReadResult{
				found:       true
				ts:          meta.create_ts
				val:         clone_bytes(val_view)
				initialized: true
			}
		}
	}
	return MvccReadResult{
		found:       false
		ts:          0
		val:         []u8{}
		initialized: true
	}
}

fn find_staged_idx(writes []StagedWrite, key []u8) int {
	for i in 0 .. writes.len {
		if bytes_equal(writes[i].key, key) {
			return i
		}
	}
	return -1
}

// tx_scan returns up to max_rows ascending entries visible to tx (merging staged writes/deletes).
pub fn (mut s MvccStore) tx_scan(mut tx MvccTx, start_mode ScanBoundMode, start_key []u8, end_mode ScanBoundMode, end_key []u8, max_rows int) !ScanResult {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	validate_scan_bounds(start_mode, start_key, end_mode, end_key, max_rows)!
	if tx.sid != s.sid || !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	read_ts := if tx.iso == .read_committed { st.visible_ts } else { tx.rts }
	init_cap := if max_rows < 64 { max_rows } else { 64 }
	mut entries := []MvccEntry{cap: init_cap}

	if read_ts > 0 {
		for i in 0 .. st.records.len {
			rec := st.records[i]
			if rec == unsafe { nil } || !rec.alive {
				continue
			}
			if !key_in_scan_bounds(rec.key, start_mode, start_key, end_mode, end_key) {
				continue
			}
			// Staged write overrides committed state for this key.
			if find_staged_idx(tx.writes, rec.key) >= 0 {
				continue
			}
			if meta := rec.chain.read_version(read_ts) {
				if !meta.deleted {
					if entries.len >= max_rows {
						for k in 0 .. entries.len {
							entries[k].destroy()
						}
						if entries.cap > 0 {
							unsafe { entries.free() }
						}
						return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'scan max_rows exceeded')
					}
					val_view := rec.chain.read(read_ts) or { []u8{} }
					entry := MvccEntry{
						key:         clone_bytes(rec.key)
						val:         clone_bytes(val_view)
						ts:          meta.create_ts
						initialized: true
					}
					if entries.len < entries.cap {
						entries << entry
					} else {
						new_cap := if entries.cap == 0 { 16 } else { entries.cap * 2 }
						capped := if new_cap > max_rows { max_rows } else { new_cap }
						mut next_entries := []MvccEntry{len: entries.len + 1, cap: capped}
						for k in 0 .. entries.len {
							next_entries[k] = entries[k]
						}
						next_entries[entries.len] = entry
						if entries.cap > 0 {
							unsafe { entries.free() }
						}
						unsafe {
							entries = next_entries
						}
					}
				}
			}
		}
	}

	for i in 0 .. tx.writes.len {
		if tx.writes[i].deleted {
			continue
		}
		if !key_in_scan_bounds(tx.writes[i].key, start_mode, start_key, end_mode, end_key) {
			continue
		}
		if entries.len >= max_rows {
			for k in 0 .. entries.len {
				entries[k].destroy()
			}
			if entries.cap > 0 {
				unsafe { entries.free() }
			}
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'scan max_rows exceeded')
		}
		entry := MvccEntry{
			key:         clone_bytes(tx.writes[i].key)
			val:         clone_bytes(tx.writes[i].val)
			ts:          0
			initialized: true
		}
		if entries.len < entries.cap {
			entries << entry
		} else {
			new_cap := if entries.cap == 0 { 16 } else { entries.cap * 2 }
			capped := if new_cap > max_rows { max_rows } else { new_cap }
			mut next_entries := []MvccEntry{len: entries.len + 1, cap: capped}
			for k in 0 .. entries.len {
				next_entries[k] = entries[k]
			}
			next_entries[entries.len] = entry
			if entries.cap > 0 {
				unsafe { entries.free() }
			}
			unsafe {
				entries = next_entries
			}
		}
	}

	sort_scan_entries(mut entries)
	return ScanResult{
		entries:     entries
		initialized: true
	}
}

// tx_put stages a write to key inside tx (invisible to other transactions until commit).
pub fn (mut s MvccStore) tx_put(mut tx MvccTx, key []u8, value []u8) ! {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if tx.sid != s.sid || !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	idx := find_staged_idx(tx.writes, key)
	if idx >= 0 {
		if tx.writes[idx].val.cap > 0 {
			unsafe { tx.writes[idx].val.free() }
		}
		tx.writes[idx].val = clone_bytes(value)
		tx.writes[idx].deleted = false
		return
	}
	baseline := if tx.iso == .read_committed { st.visible_ts } else { tx.rts }
	append_staged_write(mut tx.writes, StagedWrite{
		key:         clone_bytes(key)
		val:         clone_bytes(value)
		deleted:     false
		baseline_ts: baseline
	})
}

// tx_delete stages a deletion tombstone for key inside tx.
pub fn (mut s MvccStore) tx_delete(mut tx MvccTx, key []u8) ! {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if tx.sid != s.sid || !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	idx := find_staged_idx(tx.writes, key)
	if idx >= 0 {
		if tx.writes[idx].val.cap > 0 {
			unsafe { tx.writes[idx].val.free() }
		}
		tx.writes[idx].val = []u8{}
		tx.writes[idx].deleted = true
		return
	}
	baseline := if tx.iso == .read_committed { st.visible_ts } else { tx.rts }
	append_staged_write(mut tx.writes, StagedWrite{
		key:         clone_bytes(key)
		val:         []u8{}
		deleted:     true
		baseline_ts: baseline
	})
}

// tx_write_baseline returns the recorded conflict baseline_ts for key if currently staged in tx.
pub fn (mut s MvccStore) tx_write_baseline(tx &MvccTx, key []u8) ?u64 {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized || tx.sid != s.sid
		|| !tx.active || key.len == 0 {
		return none
	}
	idx := find_staged_idx(tx.writes, key)
	if idx < 0 {
		return none
	}
	return tx.writes[idx].baseline_ts
}

// tx_restore_staged stages (key, value, deleted) in tx preserving an explicit original baseline_ts.
pub fn (mut s MvccStore) tx_restore_staged(mut tx MvccTx, key []u8, value []u8, deleted bool, baseline_ts u64) ! {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if tx.sid != s.sid || !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := s.state
	st.mtx.lock()
	closed := st.closed
	st.mtx.unlock()
	if closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	idx := find_staged_idx(tx.writes, key)
	if idx >= 0 {
		if tx.writes[idx].val.cap > 0 {
			unsafe { tx.writes[idx].val.free() }
		}
		tx.writes[idx].val = if deleted { []u8{} } else { clone_bytes(value) }
		tx.writes[idx].deleted = deleted
		tx.writes[idx].baseline_ts = baseline_ts
		return
	}
	append_staged_write(mut tx.writes, StagedWrite{
		key:         clone_bytes(key)
		val:         if deleted { []u8{} } else { clone_bytes(value) }
		deleted:     deleted
		baseline_ts: baseline_ts
	})
}

// tx_clear_staged discards all currently staged writes in tx (used for savepoint replay).
pub fn (mut s MvccStore) tx_clear_staged(mut tx MvccTx) ! {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	if tx.sid != s.sid || !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := s.state
	st.mtx.lock()
	closed := st.closed
	st.mtx.unlock()
	if closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	for i in 0 .. tx.writes.len {
		tx.writes[i].destroy()
	}
	tx.writes.trim(0)
}

// prepare_commit validates First-Committer-Wins conflicts (including inserts and tombstones)
// and quotas, reserving commit_ts and locking written keys until publish_prepared or abort_prepared.
pub fn (mut s MvccStore) prepare_commit(mut tx MvccTx) !PreparedCommit {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	if tx.sid != s.sid || !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if st.max_assigned_ts == max_u64 || st.next_prep_id == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'commit timestamp or prep id overflow')
	}

	// Step 1: Preflight conflicts and quotas across ALL staged writes before mutating anything.
	mut new_keys := 0
	for i in 0 .. tx.writes.len {
		w := &tx.writes[i]
		idx := st.find_key_idx(w.key)
		if idx >= 0 {
			rec := st.records[idx]
			if rec.locked_by_prep != 0 {
				return errors.new_literal(err_write_conflict, .conflict, 'key locked by concurrent prepared commit')
			}
			latest_ts := rec.chain.latest_commit_ts()
			effective_latest := if rec.last_tombstone_ts > latest_ts {
				rec.last_tombstone_ts
			} else {
				latest_ts
			}
			if effective_latest > w.baseline_ts {
				return errors.new_literal(err_write_conflict, .conflict, 'first-committer-wins write conflict')
			}
			if rec.chain.len() >= st.cfg.max_versions_per_key {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_versions_per_key exceeded')
			}
		} else {
			new_keys++
		}
	}
	if st.live_key_count + new_keys > st.cfg.max_keys {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_keys exceeded')
	}

	// Step 2: Reserve monotonic commit_ts, prep_id, and lock all touched keys.
	prep_id := st.next_prep_id
	st.next_prep_id++
	st.max_assigned_ts++
	cts := st.max_assigned_ts

	for i in 0 .. tx.writes.len {
		mut rec := st.get_or_create_record(tx.writes[i].key)!
		rec.locked_by_prep = prep_id
	}

	append_pending_prep(mut st.pending_preps, PendingPrep{
		prep_id: prep_id
		cts:     cts
	})
	recompute_visible_ts(mut st)

	// Transfer staged writes and tx pin ownership to PreparedCommit.
	moved_writes := tx.writes
	tx.writes = []StagedWrite{}
	tx.active = false
	pin_id := tx.pin_id
	tx.pin_id = 0
	st.ref_count++

	return PreparedCommit{
		state:       st
		sid:         st.sid
		prep_id:     prep_id
		tx_id:       tx.id_val
		pin_id:      pin_id
		cts:         cts
		writes:      moved_writes
		active:      true
		initialized: true
	}
}

// publish_prepared atomically publishes a previously prepared commit at its reserved commit_ts.
pub fn (mut s MvccStore) publish_prepared(mut prep PreparedCommit) !u64 {
	if !s.initialized || s.state == unsafe { nil } || !prep.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or prepared commit is uninitialized')
	}
	if prep.sid != s.sid || !prep.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'prepared commit is not active')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	for i in 0 .. prep.writes.len {
		idx := st.find_key_idx(prep.writes[i].key)
		if idx < 0 {
			return errors.new_literal(err_tx_not_active, .conflict, 'prepared key record missing')
		}
		mut rec := st.records[idx]
		rec.chain.prepend_committed(prep.tx_id, prep.cts, prep.writes[i].deleted, prep.writes[i].val)!
		if prep.writes[i].deleted && prep.cts > rec.last_tombstone_ts {
			rec.last_tombstone_ts = prep.cts
		}
		rec.locked_by_prep = 0
	}
	remove_pending_prep(mut st.pending_preps, prep.prep_id)
	if prep.cts > st.max_published_ts {
		st.max_published_ts = prep.cts
	}
	recompute_visible_ts(mut st)
	remove_pin_by_id(mut st.tx_pins, prep.pin_id)
	prep.active = false
	free_staged_writes(mut prep.writes)
	return prep.cts
}

// abort_prepared cancels a PreparedCommit without making any staged write visible.
pub fn (mut s MvccStore) abort_prepared(mut prep PreparedCommit) ! {
	if !s.initialized || s.state == unsafe { nil } || !prep.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or prepared commit is uninitialized')
	}
	if prep.sid != s.sid {
		return errors.new_literal(err_tx_not_active, .conflict, 'prepared commit belongs to another store')
	}
	if !prep.active {
		return
	}
	mut st := s.state
	st.mtx.lock()
	st.abort_prepared_locked(prep.prep_id, prep.pin_id, prep.writes)
	st.mtx.unlock()
	prep.active = false
	free_staged_writes(mut prep.writes)
}

// commit validates First-Committer-Wins conflicts and publishes all staged writes atomically.
pub fn (mut s MvccStore) commit(mut tx MvccTx) !u64 {
	mut prep := s.prepare_commit(mut tx)!
	defer {
		prep.destroy()
	}
	cts := s.publish_prepared(mut prep)!
	return cts
}

// rollback discards staged writes and releases tx's pin idempotently.
pub fn (mut s MvccStore) rollback(mut tx MvccTx) ! {
	if !s.initialized || s.state == unsafe { nil } || !tx.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store or tx is uninitialized')
	}
	if tx.sid != s.sid {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction belongs to another store')
	}
	if !tx.active {
		return
	}
	mut st := s.state
	st.mtx.lock()
	remove_pin_by_id(mut st.tx_pins, tx.pin_id)
	st.mtx.unlock()
	tx.active = false
	for i in 0 .. tx.writes.len {
		tx.writes[i].destroy()
	}
	tx.writes.trim(0)
}

fn pin_needs_older_version(pins []u64, older_ts u64, newer_ts u64) bool {
	for i in 0 .. pins.len {
		p := pins[i]
		if older_ts <= p && p < newer_ts {
			return true
		}
	}
	return false
}

fn any_pin_below(pins []u64, ts u64) bool {
	for i in 0 .. pins.len {
		if pins[i] < ts {
			return true
		}
	}
	return false
}

// vacuum reclaims obsolete versions and dead tombstones strictly without dropping any version
// required by an active pinned Snapshot or active MvccTx conflict baseline.
pub fn (mut s MvccStore) vacuum(requested_horizon u64) !VacuumReport {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if requested_horizon == 0 || requested_horizon > st.visible_ts {
		return errors.new_literal(err_invalid_horizon, .invalid_input, 'invalid vacuum horizon')
	}

	active_pins_count := st.snap_pins.len + st.tx_pins.len + st.recovery_pins.len
	total_pin_entries := active_pins_count + st.pending_preps.len
	mut pins := []u64{cap: total_pin_entries}
	defer {
		if pins.cap > 0 {
			unsafe { pins.free() }
		}
	}
	mut min_recovery := max_u64
	for pin in st.recovery_pins {
		pins << pin.ts
		if pin.ts < min_recovery {
			min_recovery = pin.ts
		}
	}
	mut min_pin := min_recovery
	for i in 0 .. st.snap_pins.len {
		p := st.snap_pins[i].ts
		pins << p
		if p < min_pin {
			min_pin = p
		}
	}
	for i in 0 .. st.tx_pins.len {
		p := st.tx_pins[i].ts
		pins << p
		if p < min_pin {
			min_pin = p
		}
	}
	for i in 0 .. st.pending_preps.len {
		p := if st.pending_preps[i].cts > 0 { st.pending_preps[i].cts - 1 } else { u64(0) }
		pins << p
		if p < min_pin {
			min_pin = p
		}
	}
	effective_horizon := if total_pin_entries == 0 || requested_horizon < min_pin {
		requested_horizon
	} else {
		min_pin
	}
	history_horizon := if min_recovery < requested_horizon {
		min_recovery
	} else {
		requested_horizon
	}

	mut reclaimed := u64(0)
	mut remaining := u64(0)

	for i in 0 .. st.records.len {
		mut rec := st.records[i]
		if rec == unsafe { nil } || !rec.alive {
			continue
		}
		if rec.chain.versions.len > 1 {
			mut write_idx := 1
			mut prev_retained_ts := rec.chain.versions[0].ts_val
			for j := 1; j < rec.chain.versions.len; j++ {
				v_ts := rec.chain.versions[j].ts_val
				can_reclaim := v_ts <= history_horizon
					&& (st.recovery_pins.len == 0 || v_ts < min_recovery)
					&& prev_retained_ts <= history_horizon
					&& !pin_needs_older_version(pins, v_ts, prev_retained_ts)
				if can_reclaim {
					rec.chain.versions[j].destroy()
					reclaimed++
				} else {
					prev_retained_ts = v_ts
					if write_idx != j {
						rec.chain.versions[write_idx] = rec.chain.versions[j]
					}
					write_idx++
				}
			}
			rec.chain.versions.trim(write_idx)
		}

		if rec.chain.versions.len == 1 && rec.chain.versions[0].del
			&& rec.chain.versions[0].ts_val <= history_horizon
			&& (st.recovery_pins.len == 0 || rec.chain.versions[0].ts_val < min_recovery)
			&& rec.locked_by_prep == 0
			&& !any_pin_below(pins, rec.chain.versions[0].ts_val) {
			rec.chain.versions[0].destroy()
			rec.chain.versions.trim(0)
			reclaimed++
			st.reclaim_record_slot(i)
			continue
		}

		remaining += u64(rec.chain.versions.len)
	}

	if history_horizon > st.compacted_horizon {
		st.compacted_horizon = history_horizon
	}
	return VacuumReport{
		requested_horizon:  requested_horizon
		effective_horizon:  effective_horizon
		reclaimed_versions: reclaimed
		remaining_versions: remaining
		active_pins:        active_pins_count
	}
}

// close marks the store closed idempotently.
pub fn (mut s MvccStore) close() ! {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	st.closed = true
	st.mtx.unlock()
}

// destroy releases this handle's reference idempotently under -gc none.
pub fn (mut s MvccStore) destroy() {
	if !s.initialized {
		return
	}
	s.initialized = false
	if s.state != unsafe { nil } {
		release_mvcc_state(s.state)
		s.state = unsafe { nil }
	}
}
