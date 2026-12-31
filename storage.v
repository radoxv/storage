// Module storage provides the unified embedded transactional KV Store composing
// storage.pages (STSB superblock + CoW pages), storage.wal (WAL-before-MVCC two-phase commit
// and crash replay), storage.index (CoW BPlusTree checkpoint persistence + range bounds),
// and storage.mvcc (Snapshot Isolation / Read Committed + First-Committer-Wins + Vacuum).
// Layer 3: root module of radoxv/storage.
module storage

import base.context as bctx
import base.errors
import codec
import memory
import storage.index
import storage.mvcc
import storage.pages
import storage.wal
import sync
import sync.stdatomic

// version is the current library release version matching v.mod.
pub const version = '0.3.1'

// Superblock binary framing constants (Page 1 of data.pages).
pub const store_superblock_magic = [u8(`S`), `T`, `S`, `B`]!
pub const store_format_version = u16(1)

// Local stable error codes for root module storage (40000..40099).
pub const err_invalid_config = 40001
pub const err_uninitialized = 40002
pub const err_closed = 40003
pub const err_tx_not_active = 40004
pub const err_tx_read_only = 40005
pub const err_conflict = 40006
pub const err_invalid_savepoint = 40007
pub const err_disk_full = 40008
pub const err_corrupt = 40009
pub const err_io_failed = 40010
pub const err_canceled = 40011
pub const err_deadline_exceeded = 40012
pub const err_invalid_context = 40013
pub const err_limit_exceeded = 40014
pub const err_invalid_key = 40015
pub const err_invalid_horizon = 40016
pub const err_fenced = 40017
pub const err_buffer_too_small = 40018
pub const err_invalid_recovery_pin = 40019

const kvtx_wal_page_id = u32(1)

struct StoreIdCounter {
mut:
	next u64 = 1
}

// Process-wide atomic counter for unique in-process instance_id assignment.
const store_id_counter = StoreIdCounter{}

fn next_instance_id() !u64 {
	ptr := unsafe { &u64(&store_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'store instance id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

fn next_store_id() !u64 {
	$if !windows {
		if rnd := os_random_u64_nix() {
			return rnd
		}
	}
	seq := next_instance_id()!
	mut z := seq ^ (current_pid_u64() << 32) ^ u64(C.time(unsafe { nil }))
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	z = z ^ (z >> 31)
	if z == 0 {
		z = seq
	}
	return z
}

// TxAccess selects whether a Transaction permits mutations. Zero value .unset fails closed.
pub enum TxAccess {
	unset
	read_only
	read_write
}

// TxOptions specifies explicit access, isolation, and commit durability for a Transaction.
// TxOptions.durability must be compatible with StoreConfig.durability:
// - On a .memory_only store, only .memory_only is permitted.
// - On a file-backed store, .memory_only is rejected and durability cannot exceed StoreConfig.durability.
pub struct TxOptions {
pub:
	access     TxAccess
	isolation  mvcc.IsolationLevel
	durability pages.DurabilityMode
}

// validate verifies that all TxOptions policy enums are explicitly set.
pub fn (o TxOptions) validate() ! {
	if o.access == .unset || o.isolation == .unset || o.durability == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tx options policies must not be unset')
	}
}

// StoreConfig configures all explicit bounds, durability, checksum, conflict, and recovery policies.
// Zero values and .unset enums fail closed (no hidden defaults).
// Note: active MVCC key set is bounded in memory by max_keys and persisted via checkpoint BPlusTree + WAL.
pub struct StoreConfig {
pub:
	page_size             int
	max_pages             u64
	max_wal_record_bytes  u64
	max_wal_bytes         u64
	max_keys              int
	max_versions_per_key  int
	max_active_snapshots  int
	max_active_txs        int
	max_savepoints_per_tx int
	max_key_bytes         int
	max_value_bytes       int
	max_scan_rows         int
	durability            pages.DurabilityMode
	checksum              codec.ChecksumPolicy
	recovery              wal.WalRecoveryPolicy
	conflict_policy       mvcc.ConflictPolicy
	zero_on_free          bool
}

// validate verifies every StoreConfig policy, capacity bound, and composed pager/WAL/MVCC invariant.
pub fn (c StoreConfig) validate() ! {
	if c.durability == .unset || c.checksum == .unset || c.recovery == .unset
		|| c.conflict_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'store policies must not be unset')
	}
	if c.page_size < pages.min_page_size || c.page_size > pages.max_page_size
		|| !memory.is_power_of_two(u64(c.page_size)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid store page_size')
	}
	if c.max_pages < 6 || c.max_pages > u64(max_int) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'store max_pages must be >= 6')
	}
	if c.max_keys <= 0 || c.max_versions_per_key <= 0 || c.max_active_snapshots <= 0
		|| c.max_active_txs <= 0 || c.max_savepoints_per_tx <= 0 || c.max_key_bytes <= 0
		|| c.max_value_bytes <= 0 || c.max_scan_rows <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'store bounds must be positive')
	}
	if c.max_value_bytes > max_int - 8 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_value_bytes too large')
	}
	p_cfg := pages.PagerConfig{
		page_size:    c.page_size
		max_pages:    c.max_pages
		durability:   c.durability
		checksum:     c.checksum
		zero_on_free: c.zero_on_free
	}
	p_cfg.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid composed pager config')
	}
	w_cfg := wal.WalConfig{
		durability:       c.durability
		checksum:         c.checksum
		recovery:         c.recovery
		max_record_bytes: c.max_wal_record_bytes
		max_wal_bytes:    c.max_wal_bytes
	}
	w_cfg.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid composed wal config')
	}
	m_cfg := mvcc.MvccConfig{
		max_keys:             c.max_keys
		max_versions_per_key: c.max_versions_per_key
		max_active_snapshots: c.max_active_snapshots
		max_active_txs:       c.max_active_txs
		conflict_policy:      c.conflict_policy
	}
	m_cfg.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid composed mvcc config')
	}
	mut zbp := pages.BufferPool{}
	zbp.destroy()
}

// StoreStats reports descriptive Store transaction, durability, and fencing counters.
pub struct StoreStats {
pub:
	store_id       u64
	current_ts     u64
	committed_txs  u64
	rolled_back    u64
	conflicts      u64
	durable_lsn    u64
	checkpoint_lsn u64
	fenced         bool
	closed         bool
}

// Savepoint is an opaque store- and transaction-scoped token pushed inside an active Transaction.
pub struct Savepoint {
	store_id u64
	tx_id    u64
	sp_id    u64
	depth    int
	valid    bool
}

// is_valid reports whether s is a non-zero savepoint token.
pub fn (s Savepoint) is_valid() bool {
	return s.valid && s.store_id > 0 && s.tx_id > 0 && s.sp_id > 0
}

struct SavepointEntry {
	sp_id  u64
	op_len int
}

// Row is a single-owner key/value row yielded by Cursor.next().
// Call destroy() idempotently under -gc none.
pub struct Row {
mut:
	key         []u8
	val         []u8
	initialized bool
}

// key_view returns a non-owning view of r's key bytes.
pub fn (r &Row) key_view() []u8 {
	if !r.initialized {
		return []u8{}
	}
	return r.key
}

// value_view returns a non-owning view of r's value bytes.
pub fn (r &Row) value_view() []u8 {
	if !r.initialized {
		return []u8{}
	}
	return r.val
}

// destroy frees owned key and value buffers idempotently under -gc none.
pub fn (mut r Row) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	if r.key.cap > 0 {
		unsafe { r.key.free() }
	}
	if r.val.cap > 0 {
		unsafe { r.val.free() }
	}
	r.key = []u8{}
	r.val = []u8{}
}

// GetResult owns a value returned by Transaction.get().
// Call destroy() idempotently under -gc none.
pub struct GetResult {
mut:
	found       bool
	val         []u8
	initialized bool
}

// is_found reports whether the requested key existed in the transaction's view.
pub fn (r &GetResult) is_found() bool {
	return r.initialized && r.found
}

// value_view returns a non-owning view of the found value bytes.
pub fn (r &GetResult) value_view() []u8 {
	if !r.initialized || !r.found {
		return []u8{}
	}
	return r.val
}

// destroy frees owned value bytes idempotently under -gc none.
pub fn (mut r GetResult) destroy() {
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

// unbounded_bound returns an unbounded index.RangeBound for Store range scans.
pub fn unbounded_bound() index.RangeBound {
	return index.unbounded_bound()
}

// inclusive_bound returns an inclusive index.RangeBound borrowing key.
pub fn inclusive_bound(key []u8) index.RangeBound {
	return index.inclusive_bound(key)
}

// exclusive_bound returns an exclusive index.RangeBound borrowing key.
pub fn exclusive_bound(key []u8) index.RangeBound {
	return index.exclusive_bound(key)
}

@[heap]
struct StoreState {
mut:
	mtx                  &sync.Mutex = unsafe { nil }
	ref_count            u64
	store_id             u64
	instance_id          u64
	cfg                  StoreConfig
	is_mem               bool
	dir_path             string
	lock_path            string
	pages_path           string
	wal_path             string
	lock_held            bool
	lock_fd              i32     = -1
	lock_win_h           voidptr = unsafe { nil }
	pager                pages.Pager
	wal_log              wal.Wal
	mvcc_store           mvcc.MvccStore
	btree_meta_id        pages.PageId
	active_sb_slot       u8  = 1
	sb_generation        u64 = 1
	checkpoint_lsn       u64
	last_commit_ts       u64
	recovery_baseline_ts u64
	committed_txs        u64
	rolled_back          u64
	conflicts            u64
	next_tx_id           u64 = 1
	next_sp_id           u64 = 1
	fenced               bool
	closed               bool
}

fn (mut st StoreState) release_lock_unlocked() {
	if !st.lock_held {
		return
	}
	st.lock_held = false
	$if !windows {
		release_store_lock_nix(st.lock_fd)
		st.lock_fd = -1
	} $else {
		release_store_lock_win(st.lock_win_h)
		st.lock_win_h = unsafe { nil }
	}
}

fn (mut st StoreState) close_resources_unlocked() {
	if st.closed {
		return
	}
	st.closed = true
	st.mvcc_store.close() or { errors.destroy_error(err) }
	st.wal_log.close() or { errors.destroy_error(err) }
	st.pager.close() or { errors.destroy_error(err) }
	st.release_lock_unlocked()
}

fn release_store_state(st_in &StoreState) {
	if st_in == unsafe { nil } {
		return
	}
	mut st := unsafe { st_in }
	st.mtx.lock()
	if st.ref_count > 0 {
		st.ref_count--
	}
	should_free := st.ref_count == 0
	if should_free {
		st.close_resources_unlocked()
	}
	st.mtx.unlock()
	if !should_free {
		return
	}
	st.mvcc_store.destroy()
	st.wal_log.destroy()
	st.pager.destroy()
	unsafe {
		if st.dir_path != '' {
			st.dir_path.free()
		}
		if st.lock_path != '' {
			st.lock_path.free()
		}
		if st.pages_path != '' {
			st.pages_path.free()
		}
		if st.wal_path != '' {
			st.wal_path.free()
		}
		if st.mtx != nil {
			st.mtx.destroy()
			free(voidptr(st.mtx))
		}
		free(voidptr(st))
	}
}

fn check_ctx(ctx &bctx.Context) ! {
	if unsafe { ctx == nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
	ctx.check() or {
		c := errors.code_of(err)
		cat := errors.category_of(err)
		errors.destroy_error(err)
		if c == bctx.err_canceled || cat == .canceled {
			return errors.new_literal(err_canceled, .canceled, 'operation canceled')
		}
		if c == bctx.err_deadline_exceeded || cat == .timeout {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'operation deadline exceeded')
		}
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
}

fn map_pager_err(err IError) IError {
	c := errors.code_of(err)
	errors.destroy_error(err)
	return match c {
		pages.err_invalid_config {
			errors.new_literal(err_invalid_config, .invalid_input, 'invalid pager config')
		}
		pages.err_closed { errors.new_literal(err_closed, .closed, 'pager is closed') }
		pages.err_disk_full { errors.new_literal(err_disk_full, .limit_exceeded, 'disk full') }
		pages.err_corrupt_page, pages.err_invalid_page_id {
			errors.new_literal(err_corrupt, .corrupt, 'corrupt page data')
		}
		pages.err_buffer_too_small, pages.err_overflow {
			errors.new_literal(err_limit_exceeded, .limit_exceeded, 'pager limit exceeded')
		}
		else { errors.new_literal(err_io_failed, .unavailable, 'pager I/O failed') }
	}
}

fn map_wal_err(err IError) IError {
	c := errors.code_of(err)
	errors.destroy_error(err)
	return match c {
		wal.err_invalid_config {
			errors.new_literal(err_invalid_config, .invalid_input, 'invalid wal config')
		}
		wal.err_closed { errors.new_literal(err_closed, .closed, 'wal is closed') }
		wal.err_corrupt_record { errors.new_literal(err_corrupt, .corrupt, 'corrupt wal record') }
		wal.err_limit_exceeded, wal.err_buffer_too_small {
			errors.new_literal(err_disk_full, .limit_exceeded, 'wal space limit exceeded')
		}
		wal.err_canceled { errors.new_literal(err_canceled, .canceled, 'operation canceled') }
		wal.err_deadline_exceeded {
			errors.new_literal(err_deadline_exceeded, .timeout, 'operation deadline exceeded')
		}
		wal.err_invalid_context {
			errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
		}
		wal.err_checkpoint_unsafe, wal.err_wal_order_violation, wal.err_page_locked,
		wal.err_invalid_tx {
			errors.new_literal(err_conflict, .conflict, 'wal state conflict')
		}
		else { errors.new_literal(err_io_failed, .unavailable, 'wal I/O failed') }
	}
}

fn map_index_err_code(c int) IError {
	return match c {
		index.err_invalid_config {
			errors.new_literal(err_invalid_config, .invalid_input, 'invalid index config')
		}
		index.err_closed { errors.new_literal(err_closed, .closed, 'index pager is closed') }
		index.err_invalid_key, index.err_invalid_range {
			errors.new_literal(err_invalid_key, .invalid_input, 'invalid index key or range')
		}
		index.err_corrupt_index { errors.new_literal(err_corrupt, .corrupt, 'corrupt index page') }
		index.err_budget_exceeded {
			errors.new_literal(err_limit_exceeded, .limit_exceeded, 'index limit exceeded')
		}
		index.err_duplicate_key {
			errors.new_literal(err_conflict, .conflict, 'duplicate index key')
		}
		else { errors.new_literal(err_io_failed, .unavailable, 'index I/O failed') }
	}
}

fn map_index_err(err IError) IError {
	c := errors.code_of(err)
	errors.destroy_error(err)
	return map_index_err_code(c)
}

fn map_mvcc_err(err IError) IError {
	c := errors.code_of(err)
	errors.destroy_error(err)
	return match c {
		mvcc.err_invalid_config {
			errors.new_literal(err_invalid_config, .invalid_input, 'invalid mvcc config')
		}
		mvcc.err_closed { errors.new_literal(err_closed, .closed, 'store is closed') }
		mvcc.err_write_conflict {
			errors.new_literal(err_conflict, .conflict, 'write-write conflict')
		}
		mvcc.err_tx_not_active {
			errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
		}
		mvcc.err_limit_exceeded, mvcc.err_overflow {
			errors.new_literal(err_limit_exceeded, .limit_exceeded, 'mvcc capacity limit exceeded')
		}
		mvcc.err_invalid_key { errors.new_literal(err_invalid_key, .invalid_input, 'invalid key') }
		mvcc.err_invalid_horizon {
			errors.new_literal(err_invalid_horizon, .invalid_input, 'invalid vacuum horizon')
		}
		mvcc.err_invalid_recovery_pin {
			errors.new_literal(err_invalid_recovery_pin, .invalid_input, 'invalid recovery pin')
		}
		else { errors.new_literal(err_invalid_config, .invalid_input, 'mvcc operation failed') }
	}
}

fn compare_bytes(a []u8, b []u8) int {
	n := if a.len < b.len { a.len } else { b.len }
	for i in 0 .. n {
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

fn to_mvcc_bound_mode(m index.BoundMode) !mvcc.ScanBoundMode {
	return match m {
		.unbounded { mvcc.ScanBoundMode.unbounded }
		.inclusive { mvcc.ScanBoundMode.inclusive }
		.exclusive { mvcc.ScanBoundMode.exclusive }
		.unset {
			errors.new_literal(err_invalid_key, .invalid_input, 'range bound must not be unset')
		}
	}
}

// Cursor is a bounded, fallible ordered range cursor over a Transaction's snapshot.
// Retains a ref-counted handle to Store state so next() detects store closure, fencing,
// or injected read faults even after yielding initial rows.
// Single owner; call destroy() idempotently under -gc none.
pub struct Cursor {
mut:
	state       &StoreState = unsafe { nil }
	rows        []Row
	idx         int
	initialized bool
}

// next advances the cursor, returning (Row{}, false) strictly at clean end of range.
// Closed-store, fenced-store, I/O, and corruption errors are propagated explicitly.
pub fn (mut c Cursor) next() !(Row, bool) {
	if !c.initialized || c.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'cursor is uninitialized')
	}
	mut st := c.state
	st.mtx.lock()
	closed := st.closed
	fenced := st.fenced
	st.mtx.unlock()
	if closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if c.idx >= c.rows.len {
		return Row{}, false
	}
	row := c.rows[c.idx]
	c.rows[c.idx] = Row{}
	c.idx++
	return row, true
}

// destroy releases cursor rows and Store reference idempotently under -gc none.
pub fn (mut c Cursor) destroy() {
	if !c.initialized {
		return
	}
	c.initialized = false
	for i in 0 .. c.rows.len {
		c.rows[i].destroy()
	}
	if c.rows.cap > 0 {
		unsafe { c.rows.free() }
	}
	c.rows = []Row{}
	release_store_state(c.state)
	c.state = unsafe { nil }
}

// Transaction is a single-owner ref-counted transactional handle bound to a Store.
// Call commit() or rollback(), and always call destroy() idempotently under -gc none.
pub struct Transaction {
mut:
	state       &StoreState = unsafe { nil }
	mvcc_tx     mvcc.MvccTx
	access      TxAccess
	durability  pages.DurabilityMode
	ops         []TxOp
	savepoints  []SavepointEntry
	tx_id       u64
	active      bool
	initialized bool
}

// id returns the transaction's monotonic identifier.
pub fn (tx &Transaction) id() u64 {
	return tx.tx_id
}

// is_active reports whether tx is open and neither committed nor rolled back.
pub fn (tx &Transaction) is_active() bool {
	return tx.initialized && tx.active
}

// get reads key within tx's isolation snapshot (including uncommitted writes of tx).
pub fn (mut tx Transaction) get(key []u8) !GetResult {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if key.len == 0 || key.len > st.cfg.max_key_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key length')
	}
	mut res := st.mvcc_store.tx_get(mut tx.mvcc_tx, key) or { return map_mvcc_err(err) }
	defer {
		res.destroy()
	}
	if !res.is_found() {
		return GetResult{
			found:       false
			val:         []u8{}
			initialized: true
		}
	}
	return GetResult{
		found:       true
		val:         clone_bytes(res.value_view())
		initialized: true
	}
}

// put stages key -> value inside tx, failing on read-only tx or size ceiling violation.
pub fn (mut tx Transaction) put(key []u8, value []u8) ! {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if tx.access != .read_write {
		return errors.new_literal(err_tx_read_only, .invalid_input, 'transaction is read-only')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if key.len > st.cfg.max_key_bytes || value.len > st.cfg.max_value_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'key or value exceeds configured limit')
	}
	st.mvcc_store.tx_put(mut tx.mvcc_tx, key, value) or { return map_mvcc_err(err) }
	baseline_ts := st.mvcc_store.tx_write_baseline(&tx.mvcc_tx, key) or { u64(0) }
	append_tx_op(mut tx.ops, TxOp{
		is_delete:   false
		baseline_ts: baseline_ts
		key:         clone_bytes(key)
		val:         clone_bytes(value)
	})
}

// delete stages a deletion of key inside tx.
pub fn (mut tx Transaction) delete(key []u8) ! {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if tx.access != .read_write {
		return errors.new_literal(err_tx_read_only, .invalid_input, 'transaction is read-only')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	if key.len > st.cfg.max_key_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'key exceeds max_key_bytes')
	}
	st.mvcc_store.tx_delete(mut tx.mvcc_tx, key) or { return map_mvcc_err(err) }
	baseline_ts := st.mvcc_store.tx_write_baseline(&tx.mvcc_tx, key) or { u64(0) }
	append_tx_op(mut tx.ops, TxOp{
		is_delete:   true
		baseline_ts: baseline_ts
		key:         clone_bytes(key)
		val:         []u8{}
	})
}

// savepoint pushes a nested Savepoint onto tx's savepoint stack.
pub fn (mut tx Transaction) savepoint() !Savepoint {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if tx.access != .read_write {
		return errors.new_literal(err_tx_read_only, .invalid_input, 'cannot create savepoint on read-only transaction')
	}
	if tx.savepoints.len >= st.cfg.max_savepoints_per_tx {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max_savepoints_per_tx exceeded')
	}
	sp_id := st.next_sp_id
	st.next_sp_id++
	depth := tx.savepoints.len + 1
	tx.savepoints << SavepointEntry{
		sp_id:  sp_id
		op_len: tx.ops.len
	}
	return Savepoint{
		store_id: st.instance_id
		tx_id:    tx.tx_id
		sp_id:    sp_id
		depth:    depth
		valid:    true
	}
}

// rollback_to reverts staged writes back to sp and invalidates any deeper nested savepoints.
pub fn (mut tx Transaction) rollback_to(sp Savepoint) ! {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if !sp.is_valid() || sp.store_id != st.instance_id || sp.tx_id != tx.tx_id {
		return errors.new_literal(err_invalid_savepoint, .invalid_input, 'invalid savepoint scope')
	}
	mut idx := -1
	for i in 0 .. tx.savepoints.len {
		if tx.savepoints[i].sp_id == sp.sp_id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return errors.new_literal(err_invalid_savepoint, .invalid_input, 'savepoint not found on stack')
	}
	target_op_len := tx.savepoints[idx].op_len
	tx.savepoints.trim(idx + 1)
	for i in target_op_len .. tx.ops.len {
		tx.ops[i].destroy()
	}
	tx.ops.trim(target_op_len)
	st.mvcc_store.tx_clear_staged(mut tx.mvcc_tx) or { return map_mvcc_err(err) }
	for i in 0 .. tx.ops.len {
		st.mvcc_store.tx_restore_staged(mut tx.mvcc_tx, tx.ops[i].key, tx.ops[i].val,
			tx.ops[i].is_delete, tx.ops[i].baseline_ts) or { return map_mvcc_err(err) }
	}
}

// release_savepoint removes sp (and any deeper savepoints) while keeping staged writes.
pub fn (mut tx Transaction) release_savepoint(sp Savepoint) ! {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if !sp.is_valid() || sp.store_id != st.instance_id || sp.tx_id != tx.tx_id {
		return errors.new_literal(err_invalid_savepoint, .invalid_input, 'invalid savepoint scope')
	}
	mut idx := -1
	for i in 0 .. tx.savepoints.len {
		if tx.savepoints[i].sp_id == sp.sp_id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return errors.new_literal(err_invalid_savepoint, .invalid_input, 'savepoint not found on stack')
	}
	tx.savepoints.trim(idx)
}

// scan opens a fallible ordered Cursor over [start, end) bounded by StoreConfig.max_scan_rows.
pub fn (mut tx Transaction) scan(start index.RangeBound, end index.RangeBound) !Cursor {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	s_mode := to_mvcc_bound_mode(start.mode)!
	e_mode := to_mvcc_bound_mode(end.mode)!
	if s_mode != .unbounded && e_mode != .unbounded && compare_bytes(start.key, end.key) > 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'scan start key exceeds end key')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	mut res := st.mvcc_store.tx_scan(mut tx.mvcc_tx, s_mode, start.key, e_mode, end.key,
		st.cfg.max_scan_rows) or { return map_mvcc_err(err) }
	defer {
		res.destroy()
	}
	n := res.len()
	mut rows := []Row{cap: n}
	mut ok := false
	defer {
		if !ok {
			for i in 0 .. rows.len {
				rows[i].destroy()
			}
			if rows.cap > 0 {
				unsafe { rows.free() }
			}
		}
	}
	for i in 0 .. n {
		ent := res.at(i) or { return map_mvcc_err(err) }
		rows << Row{
			key:         clone_bytes(ent.key_view())
			val:         clone_bytes(ent.value_view())
			initialized: true
		}
	}
	st.ref_count++
	ok = true
	return Cursor{
		state:       st
		rows:        rows
		idx:         0
		initialized: true
	}
}

// commit executes two-phase WAL-before-MVCC commit:
// 1. Validate MVCC conflicts & quotas via prepare_commit (0 WAL bytes written on conflict).
// 2. Append and force WAL commit record at TxOptions.durability (preflight failure aborts cleanly;
//    post-write sync failure fences the store with err_io_failed pending recovery).
// 3. Atomically publish prepared MVCC visibility and return the monotonic commit timestamp (u64).
pub fn (mut tx Transaction) commit() !u64 {
	mut unused_diff := pages.PageBitmapDiff{}
	return tx.commit_internal(false, mut unused_diff)
}

fn (mut tx Transaction) commit_internal(audit bool, mut diff pages.PageBitmapDiff) !u64 {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return errors.new_literal(err_tx_not_active, .conflict, 'transaction is not active')
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if tx.access == .read_only || tx.ops.len == 0 {
		st.mvcc_store.rollback(mut tx.mvcc_tx) or { return map_mvcc_err(err) }
		tx.active = false
		free_tx_ops(mut tx.ops)
		if tx.savepoints.cap > 0 {
			unsafe { tx.savepoints.free() }
		}
		tx.savepoints = []SavepointEntry{}
		st.committed_txs++
		return st.mvcc_store.current_ts()
	}

	mut prep := st.mvcc_store.prepare_commit(mut tx.mvcc_tx) or {
		if errors.code_of(err) == mvcc.err_write_conflict {
			st.conflicts++
		}
		st.mvcc_store.rollback(mut tx.mvcc_tx) or { errors.destroy_error(err) }
		tx.active = false
		return map_mvcc_err(err)
	}
	mut prep_done := false
	defer {
		if !prep_done {
			st.mvcc_store.abort_prepared(mut prep) or { errors.destroy_error(err) }
			prep.destroy()
		}
	}

	commit_ts := prep.commit_ts()
	kvtx := encode_kvtx_payload(commit_ts, tx.ops) or {
		tx.active = false
		return err
	}
	defer {
		if kvtx.cap > 0 {
			unsafe { kvtx.free() }
		}
	}
	p1_id := pages.new_page_id(u64(kvtx_wal_page_id)) or {
		tx.active = false
		return map_pager_err(err)
	}
	if audit {
		diff.dirtied.set(p1_id) or {
			tx.active = false
			return map_pager_err(err)
		}
	}
	if u64(kvtx.len) > st.cfg.max_wal_record_bytes {
		tx.active = false
		return errors.new_literal(err_disk_full, .limit_exceeded, 'wal record exceeds max_wal_record_bytes')
	}
	needed_wal := u64(wal.wal_overhead_bytes) * 3 + u64(kvtx.len)
	next_wal_sz := memory.checked_add_u64(st.wal_log.size_bytes(), needed_wal) or {
		errors.destroy_error(err)
		tx.active = false
		return errors.new_literal(err_disk_full, .limit_exceeded, 'wal space limit exceeded')
	}
	if next_wal_sz > st.cfg.max_wal_bytes {
		tx.active = false
		return errors.new_literal(err_disk_full, .limit_exceeded, 'wal space limit exceeded')
	}
	wal_tx_id := st.wal_log.next_lsn().raw()
	if wal_tx_id == 0 || max_u64 - wal_tx_id < 3 {
		tx.active = false
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal lsn space exhausted')
	}

	_ = st.wal_log.append_begin_deferred(wal_tx_id) or {
		if st.wal_log.is_fenced() {
			st.fenced = true
		}
		tx.active = false
		return map_wal_err(err)
	}
	_ = st.wal_log.append_page_write_deferred(wal_tx_id, wal.PageWriteDesc{
		page_id:        p1_id
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    kvtx
	}) or {
		if st.wal_log.is_fenced() {
			st.fenced = true
		} else {
			st.wal_log.append_abort(wal_tx_id) or {
				errors.destroy_error(err)
				st.fenced = true
			}
		}
		tx.active = false
		return map_wal_err(err)
	}
	commit_lsn := st.wal_log.append_commit_deferred(wal_tx_id) or {
		if st.wal_log.is_fenced() {
			st.fenced = true
		} else {
			st.wal_log.append_abort(wal_tx_id) or {
				errors.destroy_error(err)
				st.fenced = true
			}
			st.wal_log.clear_aborted_undo() or {
				errors.destroy_error(err)
				st.fenced = true
			}
		}
		tx.active = false
		return map_wal_err(err)
	}

	st.wal_log.flush_to_tier(commit_lsn, tx.durability) or {
		st.fenced = true
		tx.active = false
		return map_wal_err(err)
	}

	cts := st.mvcc_store.publish_prepared(mut prep) or { return map_mvcc_err(err) }
	prep_done = true
	prep.destroy()
	st.last_commit_ts = cts
	st.committed_txs++
	tx.active = false
	free_tx_ops(mut tx.ops)
	if tx.savepoints.cap > 0 {
		unsafe { tx.savepoints.free() }
	}
	tx.savepoints = []SavepointEntry{}
	return cts
}

// rollback discards staged writes and closes tx idempotently.
pub fn (mut tx Transaction) rollback() ! {
	if !tx.initialized || tx.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'transaction is uninitialized')
	}
	if !tx.active {
		return
	}
	mut st := tx.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	tx.active = false
	st.mvcc_store.rollback(mut tx.mvcc_tx) or { errors.destroy_error(err) }
	free_tx_ops(mut tx.ops)
	if tx.savepoints.cap > 0 {
		unsafe { tx.savepoints.free() }
	}
	tx.savepoints = []SavepointEntry{}
	st.rolled_back++
}

// destroy rolls back any uncommitted tx and releases its Store reference idempotently.
pub fn (mut tx Transaction) destroy() {
	if !tx.initialized {
		return
	}
	tx.initialized = false
	if tx.active && tx.state != unsafe { nil } {
		mut st := tx.state
		st.mtx.lock()
		tx.active = false
		st.mvcc_store.rollback(mut tx.mvcc_tx) or { errors.destroy_error(err) }
		st.rolled_back++
		st.mtx.unlock()
	}
	tx.mvcc_tx.destroy()
	free_tx_ops(mut tx.ops)
	if tx.savepoints.cap > 0 {
		unsafe { tx.savepoints.free() }
	}
	tx.savepoints = []SavepointEntry{}
	release_store_state(tx.state)
	tx.state = unsafe { nil }
}

// Store is a thread-safe ref-counted embedded transactional KV store.
// Call close() / destroy() on every handle under -gc none.
pub struct Store {
mut:
	state       &StoreState = unsafe { nil }
	closed      bool
	initialized bool
}

fn write_superblock_page(mut pager pages.Pager, slot_id pages.PageId, sb StoreSuperblock, checksum codec.ChecksumPolicy, lsn u64) ! {
	sb_bytes := encode_superblock(sb, checksum)!
	defer {
		if sb_bytes.cap > 0 {
			unsafe { sb_bytes.free() }
		}
	}
	mut p := pages.new_page(slot_id, .meta_page, pager.page_size()) or { return map_pager_err(err) }
	defer {
		p.destroy()
	}
	p.set_payload(sb_bytes, lsn) or { return map_pager_err(err) }
	pager.write_page(&p) or { return map_pager_err(err) }
}

fn read_superblock_slot(mut pager pages.Pager, slot u8, page_size int, checksum codec.ChecksumPolicy) !(bool, StoreSuperblock) {
	pid := pages.new_page_id(u64(slot)) or { return map_pager_err(err) }
	mut pg := pager.read_page(pid) or {
		c := errors.code_of(err)
		if c == pages.err_corrupt_page || c == pages.err_invalid_page_id {
			errors.destroy_error(err)
			return false, StoreSuperblock{}
		}
		return map_pager_err(err)
	}
	defer {
		pg.destroy()
	}
	sb := decode_superblock(pg.payload_view(), page_size, checksum) or {
		if errors.code_of(err) == err_corrupt {
			errors.destroy_error(err)
			return false, StoreSuperblock{}
		}
		return err
	}
	return true, sb
}

fn read_best_superblock(mut pager pages.Pager, page_size int, checksum codec.ChecksumPolicy) !(StoreSuperblock, u8) {
	has_1, sb1 := read_superblock_slot(mut pager, 1, page_size, checksum)!
	has_2, sb2 := read_superblock_slot(mut pager, 2, page_size, checksum)!
	if !has_1 && !has_2 {
		return errors.new_literal(err_corrupt, .corrupt, 'both superblock slots are corrupt')
	}
	if has_1 && (!has_2 || sb1.sb_generation >= sb2.sb_generation) {
		return sb1, u8(1)
	}
	return sb2, u8(2)
}

struct RecoveredEntry {
mut:
	key     []u8
	val     []u8
	ts      u64
	deleted bool
}

fn (mut e RecoveredEntry) destroy() {
	if e.key.cap > 0 {
		unsafe { e.key.free() }
	}
	if e.val.cap > 0 {
		unsafe { e.val.free() }
	}
	e.key = []u8{}
	e.val = []u8{}
}

fn free_recovered_entries(mut entries []RecoveredEntry) {
	for i in 0 .. entries.len {
		entries[i].destroy()
	}
	if entries.cap > 0 {
		unsafe { entries.free() }
	}
	entries = []RecoveredEntry{}
}

fn upsert_recovered_entry(mut entries []RecoveredEntry, key []u8, val []u8, ts u64, deleted bool) {
	for i in 0 .. entries.len {
		if pages.equal_bytes(entries[i].key, key) {
			if entries[i].val.cap > 0 {
				unsafe { entries[i].val.free() }
			}
			entries[i].val = if deleted { []u8{} } else { clone_bytes(val) }
			entries[i].ts = ts
			entries[i].deleted = deleted
			return
		}
	}
	if entries.len >= entries.cap {
		new_cap := if entries.cap == 0 { 16 } else { entries.cap * 2 }
		mut next := []RecoveredEntry{cap: new_cap}
		for i in 0 .. entries.len {
			next << entries[i]
		}
		if entries.cap > 0 {
			unsafe { entries.free() }
		}
		entries = unsafe { next }
	}
	entries << RecoveredEntry{
		key:     clone_bytes(key)
		val:     if deleted { []u8{} } else { clone_bytes(val) }
		ts:      ts
		deleted: deleted
	}
}

struct WalReplayCtx {
mut:
	entries         []RecoveredEntry
	max_ts          u64
	max_key_bytes   int
	max_value_bytes int
}

fn store_wal_replay_cb(lsn u64, tx_id u64, page_id pages.PageId, after_image []u8, user_data voidptr) ! {
	_ = lsn
	_ = tx_id
	_ = page_id
	mut rctx := unsafe { &WalReplayCtx(user_data) }
	commit_ts, mut ops := decode_kvtx_payload(after_image)!
	defer {
		free_tx_ops(mut ops)
	}
	if commit_ts > rctx.max_ts {
		rctx.max_ts = commit_ts
	}
	for i in 0 .. ops.len {
		if ops[i].key.len > rctx.max_key_bytes || ops[i].val.len > rctx.max_value_bytes {
			return errors.new_literal(err_corrupt, .corrupt, 'wal replay entry exceeds configured key/value limits')
		}
		upsert_recovered_entry(mut rctx.entries, ops[i].key, ops[i].val, commit_ts, ops[i].is_delete)
	}
}

fn recover_existing_store(mut pager pages.Pager, mut wal_log wal.Wal, mut ms mvcc.MvccStore, sb StoreSuperblock, cfg StoreConfig) ! {
	bt_cfg := index.BPlusTreeConfig{
		max_key_bytes:   cfg.max_key_bytes
		max_value_bytes: cfg.max_value_bytes + 8
		max_entries:     u64(cfg.max_keys)
	}
	meta_id := pages.new_page_id(sb.btree_meta_page_id) or { return map_pager_err(err) }
	mut bt := index.open_bplus_tree(mut pager, meta_id, bt_cfg) or { return map_index_err(err) }
	defer {
		bt.destroy()
	}
	mut cur := bt.range(mut pager, index.unbounded_bound(), index.unbounded_bound()) or {
		return map_index_err(err)
	}
	defer {
		cur.destroy()
	}
	mut rctx := WalReplayCtx{
		entries:         []RecoveredEntry{cap: cfg.max_keys}
		max_ts:          sb.last_commit_ts
		max_key_bytes:   cfg.max_key_bytes
		max_value_bytes: cfg.max_value_bytes
	}
	defer {
		free_recovered_entries(mut rctx.entries)
	}
	for {
		mut ent, has_next := cur.next(mut pager) or { return map_index_err(err) }
		if !has_next {
			break
		}
		ts, val := decode_btree_val(ent.value_view()) or {
			ent.destroy()
			return err
		}
		if ent.key_view().len > cfg.max_key_bytes || val.len > cfg.max_value_bytes {
			if val.cap > 0 {
				unsafe { val.free() }
			}
			ent.destroy()
			return errors.new_literal(err_corrupt, .corrupt, 'checkpoint entry exceeds configured key/value limits')
		}
		if ts > rctx.max_ts {
			rctx.max_ts = ts
		}
		upsert_recovered_entry(mut rctx.entries, ent.key_view(), val, ts, false)
		if val.cap > 0 {
			unsafe { val.free() }
		}
		ent.destroy()
	}

	_ = wal_log.replay_committed(sb.checkpoint_lsn, store_wal_replay_cb, &rctx) or {
		c := errors.code_of(err)
		if c >= 40000 && c < 40100 {
			return err
		}
		return map_wal_err(err)
	}

	for i in 0 .. rctx.entries.len {
		if rctx.entries[i].deleted {
			continue
		}
		ms.restore_committed(rctx.entries[i].key, rctx.entries[i].val, rctx.entries[i].ts,
			false) or { return map_mvcc_err(err) }
	}
	if rctx.max_ts > 0 {
		ms.advance_ts(rctx.max_ts) or { return map_mvcc_err(err) }
	}
	bg_ctx := bctx.background()
	_ = wal_log.abort_all_active(&bg_ctx) or { return map_wal_err(err) }
	wal_log.clear_aborted_undo() or { return map_wal_err(err) }
}

fn create_store_btree_raw(mut pager pages.Pager, bt_cfg index.BPlusTreeConfig) !pages.PageId {
	mut bt := &index.BPlusTree{}
	defer {
		bt.destroy()
		unsafe { free(voidptr(bt)) }
	}
	res := index.create_bplus_tree(mut pager, bt_cfg)!
	unsafe {
		*bt = res
	}
	return bt.meta_page_id()
}

fn build_checkpoint_btree(mut pager pages.Pager, bt_cfg index.BPlusTreeConfig, mut scan_res mvcc.ScanResult, mut bt_out &index.BPlusTree) ! {
	res := index.create_bplus_tree(mut pager, bt_cfg)!
	unsafe {
		*bt_out = res
	}
	mut ok := false
	defer {
		if !ok {
			bt_out.destroy_pages(mut pager) or { errors.destroy_error(err) }
			bt_out.destroy()
		}
	}
	n := scan_res.len()
	for i in 0 .. n {
		ent := scan_res.at(i)!
		enc_val := encode_btree_val(ent.commit_ts(), ent.value_view())!
		bt_out.put(mut pager, ent.key_view(), enc_val) or {
			if enc_val.cap > 0 {
				unsafe { enc_val.free() }
			}
			return err
		}
		if enc_val.cap > 0 {
			unsafe { enc_val.free() }
		}
	}
	ok = true
}

fn init_fresh_store(mut pager pages.Pager, store_id u64, cfg StoreConfig) !(pages.PageId, StoreSuperblock) {
	p1_id := pager.allocate_page(.meta_page) or { return map_pager_err(err) }
	if p1_id.raw() != 1 {
		return errors.new_literal(err_corrupt, .corrupt, 'expected superblock slot A at page 1')
	}
	p2_id := pager.allocate_page(.meta_page) or { return map_pager_err(err) }
	if p2_id.raw() != 2 {
		return errors.new_literal(err_corrupt, .corrupt, 'expected superblock slot B at page 2')
	}
	bt_cfg := index.BPlusTreeConfig{
		max_key_bytes:   cfg.max_key_bytes
		max_value_bytes: cfg.max_value_bytes + 8
		max_entries:     u64(cfg.max_keys)
	}
	bt_meta_id := create_store_btree_raw(mut pager, bt_cfg) or { return map_index_err(err) }
	cmode := checksum_policy_to_byte(cfg.checksum)!
	sb := StoreSuperblock{
		store_id:           store_id
		page_size:          u32(cfg.page_size)
		checksum_mode:      cmode
		btree_meta_page_id: bt_meta_id.raw()
		checkpoint_lsn:     0
		last_commit_ts:     0
		sb_generation:      1
	}
	write_superblock_page(mut pager, p1_id, sb, cfg.checksum, 0)!
	write_superblock_page(mut pager, p2_id, sb, cfg.checksum, 0)!
	pager.sync() or { return map_pager_err(err) }
	return bt_meta_id, sb
}

fn new_store_handle(st &StoreState) Store {
	return Store{
		state:       unsafe { st }
		closed:      false
		initialized: true
	}
}

// open_file opens or creates a file-backed Store in dir_path (acquiring exclusive writer lock,
// verifying STSB superblock / WAL store_id binding, rebuilding checkpointed BPlusTree KV state,
// and replaying committed WAL transactions past checkpoint_lsn).
pub fn open_file(dir_path string, cfg StoreConfig) !Store {
	cfg.validate()!
	if dir_path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file store config')
	}
	ensure_store_dir(dir_path)!
	mut st := unsafe { &StoreState(vcalloc(int(sizeof(StoreState)))) }
	if st == unsafe { nil } {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to allocate store state')
	}
	mut mtx := &sync.Mutex{}
	mtx.init()
	st.mtx = mtx
	st.ref_count = 1
	st.cfg = cfg
	st.is_mem = false
	st.dir_path = dir_path.clone()
	st.lock_path = join_store_path(dir_path, 'store.lock')
	st.pages_path = join_store_path(dir_path, 'data.pages')
	st.wal_path = join_store_path(dir_path, 'store.wal')
	st.lock_fd = -1
	st.next_tx_id = 1
	st.next_sp_id = 1

	mut ok := false
	defer {
		if !ok {
			release_store_state(st)
		}
	}

	$if !windows {
		st.lock_fd = acquire_store_lock_nix(st.lock_path)!
	} $else {
		st.lock_win_h = acquire_store_lock_win(st.lock_path)!
	}
	st.lock_held = true

	p_cfg := pages.PagerConfig{
		page_size:    cfg.page_size
		max_pages:    cfg.max_pages
		durability:   cfg.durability
		checksum:     cfg.checksum
		zero_on_free: cfg.zero_on_free
	}
	w_cfg := wal.WalConfig{
		durability:       cfg.durability
		checksum:         cfg.checksum
		recovery:         cfg.recovery
		max_record_bytes: cfg.max_wal_record_bytes
		max_wal_bytes:    cfg.max_wal_bytes
	}
	m_cfg := mvcc.MvccConfig{
		max_keys:             cfg.max_keys
		max_versions_per_key: cfg.max_versions_per_key
		max_active_snapshots: cfg.max_active_snapshots
		max_active_txs:       cfg.max_active_txs
		conflict_policy:      cfg.conflict_policy
	}

	pages_exists, _ := file_exists_and_size(st.pages_path)
	wal_exists, wal_size := file_exists_and_size(st.wal_path)
	if pages_exists && (!wal_exists || wal_size == 0) {
		return errors.new_literal(err_corrupt, .corrupt, 'existing data.pages without valid store.wal')
	}
	if !pages_exists && wal_exists {
		return errors.new_literal(err_corrupt, .corrupt, 'existing store.wal without data.pages')
	}

	st.pager = pages.open_file(st.pages_path, p_cfg) or { return map_pager_err(err) }
	st.mvcc_store = mvcc.new_mvcc_store(m_cfg) or { return map_mvcc_err(err) }

	mut sb := StoreSuperblock{}
	mut bt_meta_id := pages.PageId{}
	mut active_slot := u8(1)
	if !pages_exists {
		if st.pager.page_count() != 0 {
			return errors.new_literal(err_corrupt, .corrupt, 'unexpected non-empty pager on fresh store')
		}
		sid := next_store_id()!
		bt_meta_id, sb = init_fresh_store(mut st.pager, sid, cfg)!
		st.wal_log = wal.open_file(st.wal_path, sid, w_cfg) or { return map_wal_err(err) }
	} else {
		if st.pager.page_count() < 3 {
			return errors.new_literal(err_corrupt, .corrupt, 'existing data.pages missing superblock slots')
		}
		sb, active_slot = read_best_superblock(mut st.pager, cfg.page_size, cfg.checksum)!
		bt_meta_id = pages.new_page_id(sb.btree_meta_page_id) or { return map_pager_err(err) }
		st.wal_log = wal.open_file(st.wal_path, sb.store_id, w_cfg) or { return map_wal_err(err) }
		if sb.checkpoint_lsn > 0 && st.wal_log.next_lsn().raw() <= sb.checkpoint_lsn {
			return errors.new_literal(err_corrupt, .corrupt, 'wal next_lsn behind superblock checkpoint_lsn')
		}
		if st.wal_log.checkpoint_lsn().raw() > sb.checkpoint_lsn {
			return errors.new_literal(err_corrupt, .corrupt, 'wal checkpoint_lsn ahead of superblock checkpoint_lsn')
		}
		recover_existing_store(mut st.pager, mut st.wal_log, mut st.mvcc_store, sb, cfg)!
	}

	st.store_id = sb.store_id
	st.instance_id = next_instance_id()!
	st.btree_meta_id = bt_meta_id
	st.active_sb_slot = active_slot
	st.sb_generation = sb.sb_generation
	st.checkpoint_lsn = sb.checkpoint_lsn
	st.last_commit_ts = st.mvcc_store.current_ts()
	st.recovery_baseline_ts = st.last_commit_ts
	ok = true
	return new_store_handle(st)
}

// open_memory opens an in-memory Store supporting fault injection and full MVCC/WAL semantics.
pub fn open_memory(cfg StoreConfig) !Store {
	cfg.validate()!
	p_cfg := pages.PagerConfig{
		page_size:    cfg.page_size
		max_pages:    cfg.max_pages
		durability:   .memory_only
		checksum:     cfg.checksum
		zero_on_free: cfg.zero_on_free
	}
	w_cfg := wal.WalConfig{
		durability:       .memory_only
		checksum:         cfg.checksum
		recovery:         cfg.recovery
		max_record_bytes: cfg.max_wal_record_bytes
		max_wal_bytes:    cfg.max_wal_bytes
	}
	m_cfg := mvcc.MvccConfig{
		max_keys:             cfg.max_keys
		max_versions_per_key: cfg.max_versions_per_key
		max_active_snapshots: cfg.max_active_snapshots
		max_active_txs:       cfg.max_active_txs
		conflict_policy:      cfg.conflict_policy
	}
	mut wal_log := wal.open_memory(w_cfg) or { return map_wal_err(err) }
	mut wal_owned := true
	defer {
		if wal_owned {
			wal_log.destroy()
		}
	}
	sid := wal_log.id()
	mut pager := pages.open_memory(p_cfg) or { return map_pager_err(err) }
	mut pager_owned := true
	defer {
		if pager_owned {
			pager.destroy()
		}
	}
	mut ms := mvcc.new_mvcc_store(m_cfg) or { return map_mvcc_err(err) }
	mut ms_owned := true
	defer {
		if ms_owned {
			ms.destroy()
		}
	}

	bt_meta_id, sb := init_fresh_store(mut pager, sid, cfg)!
	inst_id := next_instance_id()!
	mut mtx := &sync.Mutex{}
	mtx.init()
	mut st := &StoreState{
		mtx:            mtx
		ref_count:      1
		store_id:       sb.store_id
		instance_id:    inst_id
		cfg:            cfg
		is_mem:         true
		pager:          pager
		wal_log:        wal_log
		mvcc_store:     ms
		btree_meta_id:  bt_meta_id
		active_sb_slot: 1
		sb_generation:  sb.sb_generation
		checkpoint_lsn: 0
		last_commit_ts: 0
	}
	pager_owned = false
	wal_owned = false
	ms_owned = false
	return new_store_handle(st)
}

// open_memory_from_images reconstructs an in-memory Store from exported raw pages and WAL images,
// running the identical superblock + BPlusTree + WAL crash recovery path as open_file.
pub fn open_memory_from_images(pages_raw []u8, wal_raw []u8, cfg StoreConfig) !Store {
	cfg.validate()!
	p_cfg := pages.PagerConfig{
		page_size:    cfg.page_size
		max_pages:    cfg.max_pages
		durability:   .memory_only
		checksum:     cfg.checksum
		zero_on_free: cfg.zero_on_free
	}
	w_cfg := wal.WalConfig{
		durability:       .memory_only
		checksum:         cfg.checksum
		recovery:         cfg.recovery
		max_record_bytes: cfg.max_wal_record_bytes
		max_wal_bytes:    cfg.max_wal_bytes
	}
	m_cfg := mvcc.MvccConfig{
		max_keys:             cfg.max_keys
		max_versions_per_key: cfg.max_versions_per_key
		max_active_snapshots: cfg.max_active_snapshots
		max_active_txs:       cfg.max_active_txs
		conflict_policy:      cfg.conflict_policy
	}
	mut pager := pages.open_memory_from_bytes(pages_raw, p_cfg) or { return map_pager_err(err) }
	mut pager_owned := true
	defer {
		if pager_owned {
			pager.destroy()
		}
	}
	sb, active_slot := read_best_superblock(mut pager, cfg.page_size, cfg.checksum)!

	mut wal_log := wal.open_memory_from_bytes(wal_raw, sb.store_id, w_cfg) or {
		return map_wal_err(err)
	}
	mut wal_owned := true
	defer {
		if wal_owned {
			wal_log.destroy()
		}
	}
	if sb.checkpoint_lsn > 0 && wal_log.next_lsn().raw() <= sb.checkpoint_lsn {
		return errors.new_literal(err_corrupt, .corrupt, 'wal next_lsn behind superblock checkpoint_lsn')
	}
	if wal_log.checkpoint_lsn().raw() > sb.checkpoint_lsn {
		return errors.new_literal(err_corrupt, .corrupt, 'wal checkpoint_lsn ahead of superblock checkpoint_lsn')
	}
	mut ms := mvcc.new_mvcc_store(m_cfg) or { return map_mvcc_err(err) }
	mut ms_owned := true
	defer {
		if ms_owned {
			ms.destroy()
		}
	}
	recover_existing_store(mut pager, mut wal_log, mut ms, sb, cfg)!

	bt_meta_id := pages.new_page_id(sb.btree_meta_page_id) or { return map_pager_err(err) }
	inst_id := next_instance_id()!
	mut mtx := &sync.Mutex{}
	mtx.init()
	mut st := &StoreState{
		mtx:                  mtx
		ref_count:            1
		store_id:             sb.store_id
		instance_id:          inst_id
		cfg:                  cfg
		is_mem:               true
		pager:                pager
		wal_log:              wal_log
		mvcc_store:           ms
		btree_meta_id:        bt_meta_id
		active_sb_slot:       active_slot
		sb_generation:        sb.sb_generation
		checkpoint_lsn:       sb.checkpoint_lsn
		last_commit_ts:       ms.current_ts()
		recovery_baseline_ts: ms.current_ts()
	}
	pager_owned = false
	wal_owned = false
	ms_owned = false
	return new_store_handle(st)
}

// clone_handle acquires a thread-safe ref-counted handle to the same Store.
pub fn (mut s Store) clone_handle() !Store {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	st.ref_count++
	return new_store_handle(st)
}

// export_images_into copies the current raw backing pages and WAL images into caller buffers
// (for deterministic crash-without-graceful-close simulation in memory).
// If either buffer is too small, it returns err_buffer_too_small without modifying either.
pub fn (s &Store) export_images_into(mut pages_dst []u8, mut wal_dst []u8) !(int, int) {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	mut st := unsafe { s.state }
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	pages_len := st.pager.raw_size_bytes()
	wal_len := st.wal_log.size_bytes()
	if u64(pages_dst.len) < pages_len || u64(wal_dst.len) < wal_len {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for store images')
	}
	p_bytes := st.pager.copy_raw_bytes_into(mut pages_dst) or { return map_pager_err(err) }
	w_bytes := st.wal_log.copy_raw_bytes_into(mut wal_dst) or { return map_wal_err(err) }
	return p_bytes, w_bytes
}

// current_ts returns the latest committed MVCC timestamp (0 before first commit).
pub fn (s &Store) current_ts() u64 {
	if !s.initialized || s.state == unsafe { nil } {
		return 0
	}
	mut st := unsafe { s.state }
	st.mtx.lock()
	ts := st.mvcc_store.current_ts()
	st.mtx.unlock()
	return ts
}

// set_pager_fault installs a deterministic FaultSpec on the store's backing Pager.
pub fn (mut s Store) set_pager_fault(spec pages.FaultSpec) ! {
	spec.validate()!
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	st.pager.set_fault(spec) or { return map_pager_err(err) }
}

// set_wal_fault installs a deterministic FaultSpec on the store's backing Wal.
pub fn (mut s Store) set_wal_fault(spec pages.FaultSpec) ! {
	spec.validate()!
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	st.wal_log.set_fault(spec) or { return map_wal_err(err) }
}

// clear_faults removes any active fault specifications on pager and WAL.
pub fn (mut s Store) clear_faults() {
	if !s.initialized || s.state == unsafe { nil } {
		return
	}
	mut st := s.state
	st.mtx.lock()
	st.pager.clear_fault()
	st.wal_log.clear_fault()
	st.mtx.unlock()
}

// begin starts a new Transaction honoring ctx cancellation/deadlines and explicit opts.
pub fn (mut s Store) begin(ctx &bctx.Context, opts TxOptions) !Transaction {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	check_ctx(ctx)!
	opts.validate()!
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	if st.is_mem {
		if opts.durability != .memory_only {
			return errors.new_literal(err_invalid_config, .invalid_input, 'memory store requires .memory_only tx durability')
		}
	} else {
		if opts.durability == .memory_only
			|| pages.durability_rank(opts.durability) > pages.durability_rank(st.cfg.durability) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'tx durability incompatible with file store')
		}
	}
	mut mvcc_tx := st.mvcc_store.begin(opts.isolation) or { return map_mvcc_err(err) }
	tx_id := st.next_tx_id
	st.next_tx_id++
	st.ref_count++
	return Transaction{
		state:       st
		mvcc_tx:     mvcc_tx
		access:      opts.access
		durability:  opts.durability
		ops:         []TxOp{cap: 16}
		savepoints:  []SavepointEntry{cap: st.cfg.max_savepoints_per_tx}
		tx_id:       tx_id
		active:      true
		initialized: true
	}
}

// checkpoint persists the current committed KV state into the CoW BPlusTree on data.pages,
// updates and syncs the STSB superblock, and advances the WAL checkpoint floor safely.
pub fn (mut s Store) checkpoint(ctx &bctx.Context) !wal.CheckpointRecord {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	check_ctx(ctx)!
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}

	mut snap := st.mvcc_store.snapshot() or { return map_mvcc_err(err) }
	defer {
		st.mvcc_store.close_snapshot(mut snap) or { errors.destroy_error(err) }
	}
	durable_lsn := st.wal_log.durable_lsn()
	snap_ts := snap.read_ts()

	if durable_lsn.raw() > st.checkpoint_lsn {
		mut scan_res := st.mvcc_store.scan_at(snap, .unbounded, []u8{}, .unbounded, []u8{},
			st.cfg.max_keys) or { return map_mvcc_err(err) }
		defer {
			scan_res.destroy()
		}
		bt_cfg := index.BPlusTreeConfig{
			max_key_bytes:   st.cfg.max_key_bytes
			max_value_bytes: st.cfg.max_value_bytes + 8
			max_entries:     u64(st.cfg.max_keys)
		}
		mut new_bt := &index.BPlusTree{}
		defer {
			new_bt.destroy()
			unsafe { free(voidptr(new_bt)) }
		}
		build_checkpoint_btree(mut st.pager, bt_cfg, mut scan_res, mut new_bt) or {
			c := errors.code_of(err)
			if c >= 40000 && c < 40100 {
				return err
			}
			if c >= 40500 && c < 40600 {
				return map_mvcc_err(err)
			}
			if c == index.err_budget_exceeded {
				errors.destroy_error(err)
				return errors.new_literal(err_disk_full, .limit_exceeded, 'checkpoint index page budget exceeded')
			}
			return map_index_err(err)
		}
		st.pager.sync() or {
			new_bt.destroy_pages(mut st.pager) or { errors.destroy_error(err) }
			return map_pager_err(err)
		}

		target_slot := if st.active_sb_slot == 1 { u8(2) } else { u8(1) }
		target_pid := pages.new_page_id(u64(target_slot)) or {
			new_bt.destroy_pages(mut st.pager) or { errors.destroy_error(err) }
			return map_pager_err(err)
		}
		if st.sb_generation == max_u64 {
			new_bt.destroy_pages(mut st.pager) or { errors.destroy_error(err) }
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'superblock generation overflow')
		}
		new_gen := st.sb_generation + 1
		new_meta_id := new_bt.meta_page_id()
		cmode := checksum_policy_to_byte(st.cfg.checksum)!
		sb := StoreSuperblock{
			store_id:           st.store_id
			page_size:          u32(st.cfg.page_size)
			checksum_mode:      cmode
			btree_meta_page_id: new_meta_id.raw()
			checkpoint_lsn:     durable_lsn.raw()
			last_commit_ts:     snap_ts
			sb_generation:      new_gen
		}
		prev_has_sb, prev_sb := read_superblock_slot(mut st.pager, target_slot, st.cfg.page_size,
			st.cfg.checksum) or {
			new_bt.destroy_pages(mut st.pager) or { errors.destroy_error(err) }
			return err
		}
		sb_syncs_before := st.pager.stats().syncs
		write_superblock_page(mut st.pager, target_pid, sb, st.cfg.checksum, durable_lsn.raw()) or {
			mut published := st.pager.stats().syncs > sb_syncs_before
			if !published {
				if has_sb, got_sb := read_superblock_slot(mut st.pager, target_slot,
					st.cfg.page_size, st.cfg.checksum)
				{
					if has_sb {
						unchanged := prev_has_sb && got_sb.store_id == prev_sb.store_id
							&& got_sb.page_size == prev_sb.page_size
							&& got_sb.checksum_mode == prev_sb.checksum_mode
							&& got_sb.btree_meta_page_id == prev_sb.btree_meta_page_id
							&& got_sb.checkpoint_lsn == prev_sb.checkpoint_lsn
							&& got_sb.last_commit_ts == prev_sb.last_commit_ts
							&& got_sb.sb_generation == prev_sb.sb_generation
						if !unchanged {
							published = true
						}
					}
				} else {
					// Verification read failed with non-corrupt I/O error: treat status as unknown (fail closed).
					errors.destroy_error(err)
					published = true
				}
			}
			if published {
				// Superblock publication status is confirmed or unknown: fence store and preserve both trees.
				st.fenced = true
			} else {
				new_bt.destroy_pages(mut st.pager) or { errors.destroy_error(err) }
			}
			return err
		}
		st.pager.sync() or {
			// Indeterminate superblock sync: fence store and do not free either tree.
			st.fenced = true
			return map_pager_err(err)
		}

		old_meta_id := st.btree_meta_id
		st.active_sb_slot = target_slot
		st.sb_generation = new_gen
		st.btree_meta_id = new_meta_id
		st.checkpoint_lsn = durable_lsn.raw()
		new_bt.destroy()

		mut reclaim_err_code := 0
		if old_meta_id.is_valid() && old_meta_id != st.btree_meta_id {
			mut old_bt := &index.BPlusTree{}
			defer {
				old_bt.destroy()
				unsafe { free(voidptr(old_bt)) }
			}
			if res := index.open_bplus_tree(mut st.pager, old_meta_id, bt_cfg) {
				unsafe {
					*old_bt = res
				}
				old_bt.destroy_pages(mut st.pager) or {
					reclaim_err_code = errors.code_of(err)
					errors.destroy_error(err)
				}
			} else {
				reclaim_err_code = errors.code_of(err)
				errors.destroy_error(err)
			}
		}
		ckpt := st.wal_log.checkpoint(ctx, mut st.pager, durable_lsn, 0) or {
			if st.wal_log.is_fenced() {
				st.fenced = true
			}
			return map_wal_err(err)
		}
		if reclaim_err_code != 0 {
			return map_index_err_code(reclaim_err_code)
		}
		return ckpt
	}

	if durable_lsn.raw() == 0 {
		st.pager.sync() or { return map_pager_err(err) }
		return wal.CheckpointRecord{
			checkpoint_lsn: wal.Lsn{}
			next_lsn:       st.wal_log.next_lsn()
			truncated_recs: 0
			remaining_recs: 0
		}
	}
	ckpt := st.wal_log.checkpoint(ctx, mut st.pager, durable_lsn, 0) or {
		if st.wal_log.is_fenced() {
			st.fenced = true
		}
		return map_wal_err(err)
	}
	return ckpt
}

// vacuum reclaims obsolete MVCC versions strictly within active reader/transaction horizons.
pub fn (mut s Store) vacuum(ctx &bctx.Context, horizon u64) !mvcc.VacuumReport {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	check_ctx(ctx)!
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
	rep := st.mvcc_store.vacuum(horizon) or { return map_mvcc_err(err) }
	return rep
}

// stats returns descriptive Store counters.
pub fn (s &Store) stats() StoreStats {
	if !s.initialized || s.state == unsafe { nil } {
		return StoreStats{
			closed: s.closed
		}
	}
	mut st := unsafe { s.state }
	st.mtx.lock()
	res := StoreStats{
		store_id:       st.store_id
		current_ts:     st.mvcc_store.current_ts()
		committed_txs:  st.committed_txs
		rolled_back:    st.rolled_back
		conflicts:      st.conflicts
		durable_lsn:    st.wal_log.durable_lsn().raw()
		checkpoint_lsn: st.checkpoint_lsn
		fenced:         st.fenced
		closed:         st.closed
	}
	st.mtx.unlock()
	return res
}

// close marks the Store closed and releases OS descriptors and writer lock idempotently.
pub fn (mut s Store) close() ! {
	if !s.initialized || s.state == unsafe { nil } {
		s.closed = true
		return
	}
	s.closed = true
	mut st := s.state
	st.mtx.lock()
	st.close_resources_unlocked()
	st.mtx.unlock()
}

// destroy releases this handle's reference idempotently (closing the Store when the last handle is destroyed).
pub fn (mut s Store) destroy() {
	if !s.initialized {
		s.closed = true
		return
	}
	s.initialized = false
	s.closed = true
	if s.state != unsafe { nil } {
		release_store_state(s.state)
		s.state = unsafe { nil }
	}
}
