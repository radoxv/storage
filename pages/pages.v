// Module pages provides hardware-accelerated RFC 3720 CRC32C checksumming (delegated
// to kernels.bits with verified scalar fallback), SIMD byte equality (kernels.bytes),
// explicit durability and fault-injection policies, codec.ChecksumPolicy/Writer/Reader
// framed fixed-size Page/Pager I/O, bitmap FreePageMap allocation, and pinned Clock
// BufferPool management with generational FrameHandles.
// Layer 0: zero internal storage.* imports; sole storage module importing kernels.{bits,bytes}.
module pages

import base.errors
import codec
import collections.bitset
import collections.hash
import kernels.bits
import kernels.bytes
import memory
import memory.mapped

// Fixed binary layout constants for STPG pages.
pub const page_magic = [u8(`S`), `T`, `P`, `G`]!
pub const page_format_version = u16(1)
pub const page_header_bytes = 32
pub const min_page_size = 512
pub const max_page_size = 65536

// Local stable error codes for module storage.pages (40200..40299).
pub const err_invalid_config = 40201
pub const err_uninitialized = 40202
pub const err_closed = 40203
pub const err_invalid_page_id = 40204
pub const err_corrupt_page = 40205
pub const err_disk_full = 40206
pub const err_pool_pinned = 40207
pub const err_not_pinned = 40208
pub const err_io_failed = 40209
pub const err_double_free = 40210
pub const err_buffer_too_small = 40211
pub const err_overflow = 40212
pub const err_wal_order_violation = 40213

// DurabilityMode selects the explicit persistence barrier tier.
// Zero value .unset fails closed.
pub enum DurabilityMode {
	unset
	memory_only
	buffered_write
	fsync_data
	fsync_full
}

// durability_rank returns a monotonic strength order for compatibility checks (0 for .unset).
pub fn durability_rank(m DurabilityMode) int {
	return match m {
		.unset { 0 }
		.memory_only { 1 }
		.buffered_write { 2 }
		.fsync_data { 3 }
		.fsync_full { 4 }
	}
}

// PageKind classifies the logical role stored inside a fixed-size page header.
// Zero value .unset fails closed.
pub enum PageKind {
	unset
	free_page
	data_page
	index_leaf
	index_internal
	meta_page
	overflow_page
}

// DirtyFlushPolicy controls whether dirty frames write back on eviction/flush or on dirty unpin.
// Zero value .unset fails closed.
pub enum DirtyFlushPolicy {
	unset
	write_back
	write_through
}

// FaultKind selects a deterministic fault-injection mode for crash/corruption tests.
// Zero value .unset fails closed in set_fault(); call clear_fault() to disable faults.
pub enum FaultKind {
	unset
	disk_full
	io_read_error
	io_write_error
	io_sync_error
	torn_write
	corrupt_byte
}

// FaultLifetime controls whether a FaultSpec triggers once and clears or persists until cleared.
// Zero value .unset fails closed.
pub enum FaultLifetime {
	unset
	one_shot
	sticky
}

// FaultSpec describes a deterministic injected storage fault.
// Operation counters match the fault class:
// - disk_full / io_write_error / torn_write count write operations.
// - io_read_error / corrupt_byte count read operations (corrupt_offset is 0-based within the frame).
// - io_sync_error counts sync/fsync operations.
pub struct FaultSpec {
pub:
	kind           FaultKind
	lifetime       FaultLifetime
	after_ops      u64
	torn_bytes     int
	corrupt_offset int
	corrupt_mask   u8
}

// validate verifies that s has explicit kind, lifetime, and valid fault parameters.
pub fn (s FaultSpec) validate() ! {
	if s.kind == .unset || s.lifetime == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'fault kind and lifetime must be set')
	}
	if s.kind == .torn_write && s.torn_bytes < 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'torn_bytes must be non-negative')
	}
	if s.kind == .corrupt_byte && (s.corrupt_offset < 0 || s.corrupt_mask == 0) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid corrupt_byte fault spec')
	}
}

// crc32c_init returns the initial state for incremental RFC 3720 Castagnoli CRC32C.
pub fn crc32c_init() u32 {
	return bits.crc32c_init()
}

// crc32c_update updates an incremental CRC32C state over data via kernels.bits (SSE4.2 + scalar fallback).
pub fn crc32c_update(state u32, data []u8) u32 {
	return bits.crc32c_update(state, data)
}

// crc32c_finalize finalizes an incremental CRC32C state into its RFC 3720 digest.
pub fn crc32c_finalize(state u32) u32 {
	return bits.crc32c_finalize(state)
}

// crc32c computes the RFC 3720 Castagnoli CRC32C checksum of data via kernels.bits (0 heap allocations).
pub fn crc32c(data []u8) u32 {
	return bits.crc32c(data)
}

// equal_bytes reports whether byte slices a and b are identical via kernels.bytes.
pub fn equal_bytes(a []u8, b []u8) bool {
	return bytes.equal_bytes(a, b)
}

// PageId is a 1-based opaque page identifier; zero value PageId{} is invalid.
pub struct PageId {
	id u64
}

// new_page_id constructs a validated 1-based PageId, rejecting 0.
pub fn new_page_id(id u64) !PageId {
	if id == 0 {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page id must be >= 1')
	}
	return PageId{
		id: id
	}
}

// raw returns the underlying numeric page identifier (0 if invalid).
pub fn (p PageId) raw() u64 {
	return p.id
}

// is_valid reports whether p is a non-zero page identifier.
pub fn (p PageId) is_valid() bool {
	return p.id > 0
}

// PageHeader exposes the validated header metadata of a fixed-size page.
pub struct PageHeader {
pub:
	page_id     PageId
	kind        PageKind
	page_lsn    u64
	payload_len u32
	checksum    u32
	has_crc     bool
}

// Page is a single-owner fixed-size page buffer; call destroy() idempotently under -gc none.
pub struct Page {
mut:
	id          PageId
	kind        PageKind
	lsn_val     u64
	pg_size     int
	payload_len int
	buf         []u8
	initialized bool
}

// new_page allocates a single-owner fixed-size Page of page_size bytes.
pub fn new_page(id PageId, kind PageKind, page_size int) !Page {
	if !id.is_valid() {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'invalid page id')
	}
	if kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page kind must not be unset')
	}
	if page_size < min_page_size || page_size > max_page_size
		|| !memory.is_power_of_two(u64(page_size)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid page_size')
	}
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// page_id returns the page's identifier.
pub fn (p &Page) page_id() PageId {
	return p.id
}

// kind returns the page's logical PageKind.
pub fn (p &Page) kind() PageKind {
	return p.kind
}

// lsn returns the WAL LSN recorded in the page header.
pub fn (p &Page) lsn() u64 {
	return p.lsn_val
}

// page_size returns the total page frame size in bytes.
pub fn (p &Page) page_size() int {
	return p.pg_size
}

// payload_cap returns the maximum payload byte capacity (page_size - page_header_bytes).
pub fn (p &Page) payload_cap() int {
	if !p.initialized || p.pg_size < page_header_bytes {
		return 0
	}
	return p.pg_size - page_header_bytes
}

// payload_len returns the active payload byte length stored in the page.
pub fn (p &Page) payload_len() int {
	return p.payload_len
}

// payload_view returns a non-owning read-only slice of the active page payload.
pub fn (p &Page) payload_view() []u8 {
	if !p.initialized || p.payload_len <= 0 || p.buf.len < page_header_bytes + p.payload_len {
		return []u8{}
	}
	return p.buf[page_header_bytes..page_header_bytes + p.payload_len]
}

// set_payload updates the page payload and associated WAL LSN atomically.
pub fn (mut p Page) set_payload(data []u8, lsn u64) ! {
	_ = data
	_ = lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// set_kind updates the page's PageKind, rejecting .unset.
pub fn (mut p Page) set_kind(k PageKind) ! {
	_ = k
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// destroy releases the owned page buffer idempotently under -gc none.
pub fn (mut p Page) destroy() {
	if !p.initialized {
		return
	}
	p.initialized = false
	if p.buf.cap > 0 {
		memory.zeroize_bytes(mut p.buf)
		unsafe { p.buf.free() }
	}
	p.buf = []u8{}
	p.payload_len = 0
	p.pg_size = 0
}

// PagerConfig configures a fixed-size Pager with explicit durability, checksum, and size bounds.
pub struct PagerConfig {
pub:
	page_size    int
	max_pages    u64
	durability   DurabilityMode
	checksum     codec.ChecksumPolicy
	zero_on_free bool
}

// validate verifies that all PagerConfig policies and bounds are explicitly set and valid.
pub fn (c PagerConfig) validate() ! {
	if c.durability == .unset || c.checksum == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'durability and checksum policies must be set')
	}
	if c.page_size < min_page_size || c.page_size > max_page_size
		|| !memory.is_power_of_two(u64(c.page_size)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page_size must be a power of two in [512, 65536]')
	}
	if c.max_pages == 0 || c.max_pages > u64(max_int) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_pages out of range')
	}
	_ = memory.checked_mul_u64(c.max_pages, u64(c.page_size)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'pager byte span overflow')
	}
}

// PagerStats captures descriptive Pager occupancy and I/O counters.
pub struct PagerStats {
pub:
	page_size       int
	allocated_pages u64
	max_pages       u64
	reads           u64
	writes          u64
	syncs           u64
	closed          bool
}

// FreePageMap tracks allocated 1-based PageIds using a collections.bitset.BitSet.
// Single owner; call destroy() idempotently under -gc none.
pub struct FreePageMap {
mut:
	bits        bitset.BitSet
	max_pgs     int
	alloc_count int
	initialized bool
}

// new_free_page_map constructs a FreePageMap managing 1-based PageIds in [1, max_pages].
pub fn new_free_page_map(max_pages int) !FreePageMap {
	if max_pages <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_pages must be positive')
	}
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// allocate reserves the lowest free 1-based PageId, failing with err_disk_full when exhausted.
pub fn (mut m FreePageMap) allocate() !PageId {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// release returns an allocated PageId to the free bitmap, rejecting double-free with err_double_free.
pub fn (mut m FreePageMap) release(id PageId) ! {
	_ = id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// mark_allocated marks a specific PageId allocated during recovery, rejecting duplicates.
pub fn (mut m FreePageMap) mark_allocated(id PageId) ! {
	_ = id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// is_allocated reports whether id is currently allocated (false if uninitialized or out of bounds).
pub fn (m &FreePageMap) is_allocated(id PageId) bool {
	_ = id
	return false
}

// allocated_count returns the number of currently allocated pages.
pub fn (m &FreePageMap) allocated_count() int {
	return m.alloc_count
}

// free_count returns the number of currently free pages.
pub fn (m &FreePageMap) free_count() int {
	if !m.initialized {
		return 0
	}
	return m.max_pgs - m.alloc_count
}

// max_pages returns the fixed page capacity of the bitmap.
pub fn (m &FreePageMap) max_pages() int {
	return m.max_pgs
}

// destroy releases the underlying BitSet idempotently under -gc none.
pub fn (mut m FreePageMap) destroy() {
	if !m.initialized {
		return
	}
	m.initialized = false
	m.bits.destroy()
	m.max_pgs = 0
	m.alloc_count = 0
}

// MappedInspectFn inspects a read-only file mapping inside a bounded scoped callback.
// The memory.View[u8] is valid strictly during the callback invocation and must not escape.
pub type MappedInspectFn = fn (memory.View[u8], voidptr) !

// Pager manages fixed-size checksummed page I/O over an OS file or in-memory byte store.
// Single owner; call close() / destroy() idempotently under -gc none.
pub struct Pager {
mut:
	pager_id    u64
	cfg         PagerConfig
	closed      bool
	initialized bool
}

// open_file opens or creates a file-backed Pager at path.
pub fn open_file(path string, cfg PagerConfig) !Pager {
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file pager config')
	}
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory opens an in-memory Pager supporting deterministic fault injection.
pub fn open_memory(cfg PagerConfig) !Pager {
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory_from_bytes opens an in-memory Pager initialized from raw page image bytes.
pub fn open_memory_from_bytes(raw []u8, cfg PagerConfig) !Pager {
	_ = raw
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// id returns the process-unique non-zero identifier of this Pager instance.
pub fn (p &Pager) id() u64 {
	return p.pager_id
}

// page_size returns the configured fixed page size in bytes.
pub fn (p &Pager) page_size() int {
	return p.cfg.page_size
}

// durability returns the Pager's configured DurabilityMode.
pub fn (p &Pager) durability() DurabilityMode {
	return p.cfg.durability
}

// page_count returns the number of allocated page slots.
pub fn (p &Pager) page_count() u64 {
	return 0
}

// raw_size_bytes returns the current raw byte extent of the backing image.
pub fn (p &Pager) raw_size_bytes() u64 {
	return 0
}

// stats returns descriptive Pager counters.
pub fn (p &Pager) stats() PagerStats {
	return PagerStats{
		page_size: p.cfg.page_size
		max_pages: p.cfg.max_pages
		closed:    p.closed
	}
}

// copy_raw_bytes_into copies the raw backing image into dst, failing atomically if dst is too small.
pub fn (p &Pager) copy_raw_bytes_into(mut dst []u8) !int {
	_ = dst
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// set_fault installs a deterministic fault specification for subsequent I/O operations.
pub fn (mut p Pager) set_fault(spec FaultSpec) ! {
	spec.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// clear_fault removes any active fault specification.
pub fn (mut p Pager) clear_fault() {}

// allocate_page reserves the lowest free page slot and initializes an empty valid header.
pub fn (mut p Pager) allocate_page(kind PageKind) !PageId {
	_ = kind
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// ensure_allocated ensures a specific PageId is allocated (for WAL redo recovery).
// Fails closed if id exceeds max_pages or kind is .unset; idempotent if already allocated.
pub fn (mut p Pager) ensure_allocated(id PageId, kind PageKind) ! {
	_ = id
	_ = kind
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// free_page releases an allocated page slot back to the free bitmap.
pub fn (mut p Pager) free_page(id PageId) ! {
	_ = id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// is_page_allocated reports whether id is currently allocated in p.
pub fn (p &Pager) is_page_allocated(id PageId) bool {
	_ = id
	return false
}

// read_page reads and validates a fixed-size page from backing storage.
pub fn (mut p Pager) read_page(id PageId) !Page {
	_ = id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// read_page_into reads a validated page payload into caller-supplied dst without allocating.
pub fn (mut p Pager) read_page_into(id PageId, mut dst []u8) !PageHeader {
	_ = id
	_ = dst
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// write_page serializes, checksums, and persists page according to PagerConfig.durability.
pub fn (mut p Pager) write_page(page &Page) ! {
	_ = page
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// write_page_checked enforces WAL-before-page ordering (page.lsn <= durable_wal_lsn) before writing.
pub fn (mut p Pager) write_page_checked(page &Page, durable_wal_lsn u64) ! {
	_ = page
	_ = durable_wal_lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// sync executes the explicit OS persistence barrier for the pager backing file.
pub fn (mut p Pager) sync() ! {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// inspect_file_mapped maps a file-backed Pager read-only for the duration of cb, then unmaps
// deterministically before returning so no mapping outlives pager mutations or Windows closes.
pub fn (p &Pager) inspect_file_mapped(fallback mapped.FallbackMode, cb MappedInspectFn, user_data voidptr) ! {
	_ = fallback
	_ = cb
	_ = user_data
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// close flushes and closes the underlying OS file descriptor idempotently.
pub fn (mut p Pager) close() ! {
	p.closed = true
}

// destroy closes the pager and releases all owned heap memory idempotently under -gc none.
pub fn (mut p Pager) destroy() {
	p.closed = true
	p.initialized = false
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

// BufferPool caches fixed-size pages with pin-protected Clock eviction.
// Binds to pager.id() without retaining &Pager; call destroy() idempotently under -gc none.
pub struct BufferPool {
mut:
	pool_id     u64
	pager_id    u64
	pg_size     int
	cap         int
	initialized bool
}

// new_buffer_pool constructs a BufferPool bound to pager's identity and page size.
pub fn new_buffer_pool(pager &Pager, cfg BufferPoolConfig) !BufferPool {
	_ = pager
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// pin ensures id is resident and increments its pin count, enforcing durable_wal_lsn on any
// dirty victim evicted by Clock sweep. Returns a generational FrameHandle.
pub fn (mut bp BufferPool) pin(mut pager Pager, id PageId, durable_wal_lsn u64) !FrameHandle {
	_ = pager
	_ = id
	_ = durable_wal_lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// unpin decrements the pinned frame's count and optionally marks it dirty at new_lsn.
// Under DirtyFlushPolicy.write_through, dirty unpin immediately flushes the page to pager
// respecting durable_wal_lsn (failing atomically on WAL ordering violation without losing pin state).
pub fn (mut bp BufferPool) unpin(mut pager Pager, handle FrameHandle, dirty bool, new_lsn u64, durable_wal_lsn u64) ! {
	_ = pager
	_ = handle
	_ = dirty
	_ = new_lsn
	_ = durable_wal_lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// frame_payload_view returns a non-owning view of a currently pinned frame's payload.
pub fn (bp &BufferPool) frame_payload_view(handle FrameHandle) ![]u8 {
	_ = handle
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// write_frame_payload stages an updated payload and monotonic LSN into a pinned frame.
pub fn (mut bp BufferPool) write_frame_payload(handle FrameHandle, data []u8, lsn u64) ! {
	_ = handle
	_ = data
	_ = lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// flush_page persists a dirty resident page to pager respecting durable_wal_lsn.
pub fn (mut bp BufferPool) flush_page(mut pager Pager, id PageId, durable_wal_lsn u64) ! {
	_ = pager
	_ = id
	_ = durable_wal_lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// flush_all persists all dirty resident pages to pager respecting durable_wal_lsn.
pub fn (mut bp BufferPool) flush_all(mut pager Pager, durable_wal_lsn u64) ! {
	_ = pager
	_ = durable_wal_lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// min_dirty_lsn returns the minimum recovery LSN among currently dirty frames (0 if none).
pub fn (bp &BufferPool) min_dirty_lsn() u64 {
	return 0
}

// is_resident reports whether id is currently cached in bp.
pub fn (bp &BufferPool) is_resident(id PageId) bool {
	_ = id
	return false
}

// stats returns descriptive BufferPool residency and hit/eviction counters.
pub fn (bp &BufferPool) stats() BufferPoolStats {
	return BufferPoolStats{
		capacity: bp.cap
	}
}

// destroy zeroes and frees all pooled frame buffers idempotently under -gc none.
pub fn (mut bp BufferPool) destroy() {
	bp.initialized = false
	bp.cap = 0
}
