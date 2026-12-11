// Module index provides copy-on-write page-backed BPlusTree indexes with lazy fallible
// range cursors, atomic CRC32C-verified SMNF Manifest version switching, and budgeted
// LsmTree storage (both in-memory and directory/Manifest-backed) preserving tombstones
// and pinned point-in-time snapshots across compaction.
// Layer 1: depends on storage.pages only internally.
module index

import base.errors
import codec
import storage.pages

// Binary framing constants for SMNF manifest and LSST run files.
pub const manifest_magic = [u8(`S`), `M`, `N`, `F`]!
pub const manifest_format_version = u16(1)
pub const manifest_header_bytes = 32
pub const sstable_magic = [u8(`L`), `S`, `S`, `T`]!
pub const sstable_format_version = u16(1)

// Local stable error codes for module storage.index (40400..40499).
pub const err_invalid_config = 40401
pub const err_uninitialized = 40402
pub const err_closed = 40403
pub const err_invalid_key = 40404
pub const err_invalid_range = 40405
pub const err_corrupt_index = 40406
pub const err_invalid_manifest_ref = 40407
pub const err_budget_exceeded = 40408
pub const err_io_failed = 40409
pub const err_duplicate_key = 40410
pub const err_not_found = 40411
pub const err_cursor_invalidated = 40412

// BoundMode explicitly distinguishes unbounded, inclusive, and exclusive range endpoints.
// Zero value .unset fails closed.
pub enum BoundMode {
	unset
	unbounded
	inclusive
	exclusive
}

// RangeBound specifies one endpoint of an ordered byte-key range scan.
pub struct RangeBound {
pub:
	mode BoundMode
	key  []u8
}

// unbounded_bound constructs an open-ended RangeBound.
pub fn unbounded_bound() RangeBound {
	return RangeBound{
		mode: .unbounded
	}
}

// inclusive_bound constructs an inclusive RangeBound borrowing key.
pub fn inclusive_bound(key []u8) RangeBound {
	return RangeBound{
		mode: .inclusive
		key:  key
	}
}

// exclusive_bound constructs an exclusive RangeBound borrowing key.
pub fn exclusive_bound(key []u8) RangeBound {
	return RangeBound{
		mode: .exclusive
		key:  key
	}
}

// LookupResult owns the value returned by a fallible point lookup.
// Single owner; call destroy() idempotently under -gc none.
pub struct LookupResult {
mut:
	found       bool
	val         []u8
	initialized bool
}

// is_found reports whether the looked-up key was present.
pub fn (r &LookupResult) is_found() bool {
	return r.initialized && r.found
}

// value_view returns a non-owning view of the found value bytes (empty when absent).
pub fn (r &LookupResult) value_view() []u8 {
	if !r.initialized || !r.found {
		return []u8{}
	}
	return r.val
}

// destroy frees the owned value buffer idempotently under -gc none.
pub fn (mut r LookupResult) destroy() {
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

// RemoveResult reports whether BPlusTree.remove deleted an existing key (avoids narrow !bool).
pub struct RemoveResult {
pub:
	removed bool
}

// IndexEntry is a single-owner key/value pair yielded by a RangeCursor.
// Call destroy() idempotently under -gc none.
pub struct IndexEntry {
mut:
	key         []u8
	val         []u8
	initialized bool
}

// key_view returns a non-owning view of the entry's key bytes.
pub fn (e &IndexEntry) key_view() []u8 {
	if !e.initialized {
		return []u8{}
	}
	return e.key
}

// value_view returns a non-owning view of the entry's value bytes.
pub fn (e &IndexEntry) value_view() []u8 {
	if !e.initialized {
		return []u8{}
	}
	return e.val
}

// destroy frees owned key and value buffers idempotently under -gc none.
pub fn (mut e IndexEntry) destroy() {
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

// BPlusTreeConfig configures key/value size limits and max entry count for a BPlusTree.
pub struct BPlusTreeConfig {
pub:
	max_key_bytes   int
	max_value_bytes int
	max_entries     u64
}

// validate verifies that all BPlusTreeConfig limits are strictly positive.
pub fn (c BPlusTreeConfig) validate() ! {
	if c.max_key_bytes <= 0 || c.max_value_bytes <= 0 || c.max_entries == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid bplus tree config')
	}
}

// RangeCursor is a lazy, fallible ordered cursor walking BPlusTree leaf pages on demand.
// Checks tree generation on every step (fails err_cursor_invalidated if tree mutated).
// Single owner; call destroy() idempotently under -gc none.
pub struct RangeCursor {
mut:
	pager_id     u64
	meta_id      pages.PageId
	alt_meta_id  pages.PageId
	gen_snap     u64
	tree_height  u32
	initialized  bool
	end_bound    RangeBound
	frames       []CursorFrame
	leaf_entries []LeafEntry
	leaf_pos     int
	done         bool
}

// BPlusTree is a copy-on-write page-backed persistent ordered index over a storage.pages.Pager.
// Mutations write new path pages before atomically updating the meta page root pointer.
// Single owner; call destroy() idempotently under -gc none.
pub struct BPlusTree {
mut:
	pager_id    u64
	meta_id     pages.PageId
	alt_meta_id pages.PageId
	cfg         BPlusTreeConfig
	entry_count u64
	tree_height u32
	root_id     pages.PageId
	generation  u64
	initialized bool
}

// meta_page_id returns the PageId of this tree's persistent superblock/meta page.
pub fn (t &BPlusTree) meta_page_id() pages.PageId {
	return t.meta_id
}

// len returns the number of stored key/value entries.
pub fn (t &BPlusTree) len() u64 {
	return t.entry_count
}

// height returns the current B+tree height.
pub fn (t &BPlusTree) height() u32 {
	return t.tree_height
}

// generation returns the monotonic mutation generation recorded in the meta page.
pub fn (t &BPlusTree) generation() u64 {
	return t.generation
}

// root_page_id returns the PageId of the current root node.
pub fn (t &BPlusTree) root_page_id() pages.PageId {
	return t.root_id
}

// destroy releases in-memory tree metadata idempotently under -gc none.
pub fn (mut t BPlusTree) destroy() {
	t.initialized = false
	t.alt_meta_id = pages.PageId{}
	t.entry_count = 0
	t.tree_height = 0
	t.root_id = pages.PageId{}
	t.generation = 0
}

// TableRef describes one immutable sorted table referenced by a ManifestVersion.
pub struct TableRef {
pub:
	table_id    u64
	level       u8
	min_key     []u8
	max_key     []u8
	entry_count u64
	byte_size   u64
	checksum    u32
}

// ManifestVersion captures a complete atomic set of active TableRefs at version.
// When returned by Manifest.current(), it owns all nested key slices and requires destroy().
// When passed to Manifest.publish(), publish deep-copies all fields without taking ownership.
pub struct ManifestVersion {
pub:
	version       u64
	next_table_id u64
	tables        []TableRef
}

// destroy frees owned TableRef slice and key buffers on a ManifestVersion returned by current().
pub fn (mut v ManifestVersion) destroy() {
	for i in 0 .. v.tables.len {
		if v.tables[i].min_key.cap > 0 {
			unsafe { v.tables[i].min_key.free() }
		}
		if v.tables[i].max_key.cap > 0 {
			unsafe { v.tables[i].max_key.free() }
		}
	}
	if v.tables.cap > 0 {
		unsafe { v.tables.free() }
	}
	v = ManifestVersion{}
}

// ManifestConfig configures atomic SMNF Manifest persistence and CRC32C verification.
pub struct ManifestConfig {
pub:
	durability             pages.DurabilityMode
	checksum               codec.ChecksumPolicy
	max_tables_per_version int
}

// validate verifies ManifestConfig policies and limits.
pub fn (c ManifestConfig) validate() ! {
	if c.durability == .unset || c.checksum == .unset || c.max_tables_per_version <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid manifest config')
	}
}

// Manifest coordinates atomic version switching (strictly cur_version + 1) with table-reference checks.
pub struct Manifest {
mut:
	cfg                        ManifestConfig
	cur_version                u64
	cur_tables                 int
	closed                     bool
	initialized                bool
	is_file                    bool
	file_path                  string
	cur_ver                    ManifestVersion
	raw_bytes                  []u8
	fault_active               bool
	fault                      pages.FaultSpec
	write_ops                  u64
	sync_ops                   u64
	last_publish_indeterminate bool
}

// current_version returns the latest committed manifest version number (0 if empty).
pub fn (m &Manifest) current_version() u64 {
	return m.cur_version
}

// table_count returns the number of active tables in the current manifest version.
pub fn (m &Manifest) table_count() int {
	return m.cur_tables
}

// clear_fault removes any active fault specification on m.
pub fn (mut m Manifest) clear_fault() {
	m.fault_active = false
	m.fault = pages.FaultSpec{}
}

// close marks the Manifest closed idempotently.
pub fn (mut m Manifest) close() ! {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'manifest is uninitialized')
	}
	m.closed = true
}

// LsmConfig configures a budgeted LsmTree with explicit memtable, level, and snapshot ceilings.
pub struct LsmConfig {
pub:
	memtable_max_entries int
	memtable_max_bytes   u64
	max_key_bytes        int
	max_value_bytes      int
	max_levels           int
	max_snapshots        int
	durability           pages.DurabilityMode
	checksum             codec.ChecksumPolicy
}

// validate verifies LsmConfig limits and explicit policies.
pub fn (c LsmConfig) validate() ! {
	if c.durability == .unset || c.checksum == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'lsm policies must not be unset')
	}
	if c.memtable_max_entries <= 0 || c.memtable_max_bytes == 0 || c.max_key_bytes <= 0
		|| c.max_value_bytes <= 0 || c.max_levels <= 0 || c.max_snapshots <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid lsm limits')
	}
}

// LsmSnapshot is an opaque pinned point-in-time snapshot token for an LsmTree.
pub struct LsmSnapshot {
	tree_id u64
	snap_id u64
	seq_val u64
	valid   bool
}

// seq returns the sequence watermark pinned by s.
pub fn (s LsmSnapshot) seq() u64 {
	return s.seq_val
}

// is_valid reports whether s is an active valid snapshot token.
pub fn (s LsmSnapshot) is_valid() bool {
	return s.valid
}

// CompactionReport records bytes read/written and tombstones preserved/dropped during compaction.
pub struct CompactionReport {
pub:
	runs_merged          int
	bytes_read           u64
	bytes_written        u64
	tombstones_preserved u64
	tombstones_dropped   u64
}

// LsmTree is a single-owner LSM index supporting in-memory or directory/Manifest-backed
// persistence, tombstones, pinned snapshots, and budgeted compaction.
pub struct LsmTree {
mut:
	cfg           LsmConfig
	closed        bool
	fenced        bool
	initialized   bool
	tree_id       u64
	is_dir        bool
	dir_path      string
	dir_lock      DirLock
	manifest      Manifest
	next_seq      u64
	next_table_id u64
	next_snap_id  u64
	memtable      []LsmEntry
	mem_bytes     u64
	runs          []LsmRun
	snapshots     []LsmSnapshotState
	fault_active  bool
	fault         pages.FaultSpec
	write_ops     u64
	sync_ops      u64
}

// clear_fault clears any active fault specification on l.
pub fn (mut l LsmTree) clear_fault() {
	l.fault_active = false
	l.fault = pages.FaultSpec{}
	if l.is_dir && l.manifest.initialized {
		l.manifest.clear_fault()
	}
}

// run_count returns the number of immutable sorted runs currently retained.
pub fn (l &LsmTree) run_count() int {
	if !l.initialized {
		return 0
	}
	return l.runs.len
}

// active_snapshots returns the number of currently pinned snapshots.
pub fn (l &LsmTree) active_snapshots() int {
	if !l.initialized {
		return 0
	}
	return l.snapshots.len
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

fn index_codec_limits(max_frame u64) codec.Limits {
	return codec.Limits{
		max_frame_bytes:   max_frame
		max_nesting_depth: 8
		max_elements:      1_000_000
		max_string_bytes:  max_frame
	}
}

fn read_u16_le_at(buf []u8, pos int) !u16 {
	if pos < 0 || buf.len - pos < 2 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected eof reading u16')
	}
	return u16(buf[pos]) | (u16(buf[pos + 1]) << 8)
}

fn read_u32_le_at(buf []u8, pos int) !u32 {
	if pos < 0 || buf.len - pos < 4 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected eof reading u32')
	}
	return u32(buf[pos]) | (u32(buf[pos + 1]) << 8) | (u32(buf[pos + 2]) << 16) | (u32(buf[pos + 3]) << 24)
}

fn read_u64_le_at(buf []u8, pos int) !u64 {
	if pos < 0 || buf.len - pos < 8 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected eof reading u64')
	}
	return u64(buf[pos]) | (u64(buf[pos + 1]) << 8) | (u64(buf[pos + 2]) << 16) | (u64(buf[pos + 3]) << 24) | (u64(buf[pos + 4]) << 32) | (u64(buf[pos + 5]) << 40) | (u64(buf[pos + 6]) << 48) | (u64(buf[pos + 7]) << 56)
}
