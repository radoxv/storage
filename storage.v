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

// version is the current library release version matching v.mod.
pub const version = '0.1.0'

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
	if c.max_pages < 4 || c.max_pages > u64(max_int) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'store max_pages must be >= 4')
	}
	if c.max_keys <= 0 || c.max_versions_per_key <= 0 || c.max_active_snapshots <= 0
		|| c.max_active_txs <= 0 || c.max_savepoints_per_tx <= 0 || c.max_key_bytes <= 0
		|| c.max_value_bytes <= 0 || c.max_scan_rows <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'store bounds must be positive')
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

// Cursor is a bounded, fallible ordered range cursor over a Transaction's snapshot.
// Retains a ref-counted handle to Store state so next() detects store closure, fencing,
// or injected read faults even after yielding initial rows.
// Single owner; call destroy() idempotently under -gc none.
pub struct Cursor {
mut:
	initialized bool
}

// next advances the cursor, returning (Row{}, false) strictly at clean end of range.
// Closed-store, fenced-store, I/O, and corruption errors are propagated explicitly.
pub fn (mut c Cursor) next() !(Row, bool) {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// destroy releases cursor rows and Store reference idempotently under -gc none.
pub fn (mut c Cursor) destroy() {
	c.initialized = false
}

// Transaction is a single-owner ref-counted transactional handle bound to a Store.
// Call commit() or rollback(), and always call destroy() idempotently under -gc none.
pub struct Transaction {
mut:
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
	_ = key
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// put stages key -> value inside tx, failing on read-only tx or size ceiling violation.
pub fn (mut tx Transaction) put(key []u8, value []u8) ! {
	_ = key
	_ = value
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// delete stages a deletion of key inside tx.
pub fn (mut tx Transaction) delete(key []u8) ! {
	_ = key
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// savepoint pushes a nested Savepoint onto tx's savepoint stack.
pub fn (mut tx Transaction) savepoint() !Savepoint {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// rollback_to reverts staged writes back to sp and invalidates any deeper nested savepoints.
pub fn (mut tx Transaction) rollback_to(sp Savepoint) ! {
	_ = sp
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// release_savepoint removes sp (and any deeper savepoints) while keeping staged writes.
pub fn (mut tx Transaction) release_savepoint(sp Savepoint) ! {
	_ = sp
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// scan opens a fallible ordered Cursor over [start, end) bounded by StoreConfig.max_scan_rows.
pub fn (mut tx Transaction) scan(start index.RangeBound, end index.RangeBound) !Cursor {
	_ = start
	_ = end
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// commit executes two-phase WAL-before-MVCC commit:
// 1. Validate MVCC conflicts & quotas via prepare_commit (0 WAL bytes written on conflict).
// 2. Append and force WAL commit record at TxOptions.durability (preflight failure aborts cleanly;
//    post-write sync failure fences the store with err_io_failed pending recovery).
// 3. Atomically publish prepared MVCC visibility and return the monotonic commit timestamp (u64).
pub fn (mut tx Transaction) commit() !u64 {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// rollback discards staged writes and closes tx idempotently.
pub fn (mut tx Transaction) rollback() ! {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// destroy rolls back any uncommitted tx and releases its Store reference idempotently.
pub fn (mut tx Transaction) destroy() {
	tx.active = false
	tx.initialized = false
}

// Store is a thread-safe ref-counted embedded transactional KV store.
// Call close() / destroy() on every handle under -gc none.
pub struct Store {
mut:
	closed      bool
	initialized bool
}

// open_file opens or creates a file-backed Store in dir_path (acquiring exclusive writer lock,
// verifying STSB superblock / WAL store_id binding, rebuilding checkpointed BPlusTree KV state,
// and replaying committed WAL transactions past checkpoint_lsn).
pub fn open_file(dir_path string, cfg StoreConfig) !Store {
	cfg.validate()!
	if dir_path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file store config')
	}
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory opens an in-memory Store supporting fault injection and full MVCC/WAL semantics.
pub fn open_memory(cfg StoreConfig) !Store {
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory_from_images reconstructs an in-memory Store from exported raw pages and WAL images,
// running the identical superblock + BPlusTree + WAL crash recovery path as open_file.
pub fn open_memory_from_images(pages_raw []u8, wal_raw []u8, cfg StoreConfig) !Store {
	_ = pages_raw
	_ = wal_raw
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// clone_handle acquires a thread-safe ref-counted handle to the same Store.
pub fn (mut s Store) clone_handle() !Store {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// export_images_into copies the current raw backing pages and WAL images into caller buffers
// (for deterministic crash-without-graceful-close simulation in memory).
pub fn (s &Store) export_images_into(mut pages_dst []u8, mut wal_dst []u8) !(int, int) {
	_ = pages_dst
	_ = wal_dst
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// current_ts returns the latest committed MVCC timestamp (0 before first commit).
pub fn (s &Store) current_ts() u64 {
	return 0
}

// set_pager_fault installs a deterministic FaultSpec on the store's backing Pager.
pub fn (mut s Store) set_pager_fault(spec pages.FaultSpec) ! {
	spec.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// set_wal_fault installs a deterministic FaultSpec on the store's backing Wal.
pub fn (mut s Store) set_wal_fault(spec pages.FaultSpec) ! {
	spec.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// clear_faults removes any active fault specifications on pager and WAL.
pub fn (mut s Store) clear_faults() {}

// begin starts a new Transaction honoring ctx cancellation/deadlines and explicit opts.
pub fn (mut s Store) begin(ctx &bctx.Context, opts TxOptions) !Transaction {
	_ = ctx
	opts.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// checkpoint persists the current committed KV state into the CoW BPlusTree on data.pages,
// updates and syncs the STSB superblock, and advances the WAL checkpoint floor safely.
pub fn (mut s Store) checkpoint(ctx &bctx.Context) !wal.CheckpointRecord {
	_ = ctx
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// vacuum reclaims obsolete MVCC versions strictly within active reader/transaction horizons.
pub fn (mut s Store) vacuum(ctx &bctx.Context, horizon u64) !mvcc.VacuumReport {
	_ = ctx
	_ = horizon
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// stats returns descriptive Store counters.
pub fn (s &Store) stats() StoreStats {
	return StoreStats{
		closed: s.closed
	}
}

// close marks the Store closed and releases OS descriptors and writer lock idempotently.
pub fn (mut s Store) close() ! {
	s.closed = true
}

// destroy closes the Store if needed and releases this handle's reference idempotently.
pub fn (mut s Store) destroy() {
	s.closed = true
	s.initialized = false
}
