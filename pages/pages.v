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
import kernels.bits
import kernels.bytes
import memory
import memory.mapped
import sync.stdatomic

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

// ReplacementPolicy selects the BufferPool page replacement algorithm.
// Zero value .unset fails closed in BufferPoolConfig.validate().
pub enum ReplacementPolicy {
	unset
	clock
	clock_pro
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
	buf := []u8{len: page_size, cap: page_size}
	return Page{
		id:          id
		kind:        kind
		lsn_val:     0
		pg_size:     page_size
		payload_len: 0
		buf:         buf
		initialized: true
	}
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
	if !p.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'page uninitialized')
	}
	if data.len > p.payload_cap() {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'payload exceeds page capacity')
	}
	for i in 0 .. data.len {
		p.buf[page_header_bytes + i] = data[i]
	}
	for i in page_header_bytes + data.len .. p.pg_size {
		p.buf[i] = 0
	}
	p.payload_len = data.len
	p.lsn_val = lsn
}

// set_kind updates the page's PageKind, rejecting .unset.
pub fn (mut p Page) set_kind(k PageKind) ! {
	if !p.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'page uninitialized')
	}
	if k == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page kind must not be unset')
	}
	p.kind = k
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
	bs := bitset.new_bit_set(max_pages)!
	return FreePageMap{
		bits:        bs
		max_pgs:     max_pages
		alloc_count: 0
		initialized: true
	}
}

// allocate reserves the lowest free 1-based PageId, failing with err_disk_full when exhausted.
pub fn (mut m FreePageMap) allocate() !PageId {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'free page map uninitialized')
	}
	if m.alloc_count >= m.max_pgs {
		return errors.new_literal(err_disk_full, .limit_exceeded, 'no free pages available')
	}
	for i in 0 .. m.max_pgs {
		is_set := m.bits.test(i)!
		if !is_set {
			m.bits.set(i)!
			m.alloc_count++
			return PageId{
				id: u64(i + 1)
			}
		}
	}
	return errors.new_literal(err_disk_full, .limit_exceeded, 'no free pages available')
}

// release returns an allocated PageId to the free bitmap, rejecting double-free with err_double_free.
pub fn (mut m FreePageMap) release(id PageId) ! {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'free page map uninitialized')
	}
	if !id.is_valid() || id.raw() > u64(m.max_pgs) {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page id out of bounds')
	}
	idx := int(id.raw() - 1)
	is_set := m.bits.test(idx)!
	if !is_set {
		return errors.new_literal(err_double_free, .conflict, 'page is already free')
	}
	m.bits.clear_bit(idx)!
	m.alloc_count--
}

// mark_allocated marks a specific PageId allocated during recovery, rejecting duplicates.
pub fn (mut m FreePageMap) mark_allocated(id PageId) ! {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'free page map uninitialized')
	}
	if !id.is_valid() || id.raw() > u64(m.max_pgs) {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page id out of bounds')
	}
	idx := int(id.raw() - 1)
	is_set := m.bits.test(idx)!
	if is_set {
		return errors.new_literal(err_double_free, .conflict, 'page is already allocated')
	}
	m.bits.set(idx)!
	m.alloc_count++
}

// is_allocated reports whether id is currently allocated (false if uninitialized or out of bounds).
pub fn (m &FreePageMap) is_allocated(id PageId) bool {
	if !m.initialized || !id.is_valid() || id.raw() > u64(m.max_pgs) {
		return false
	}
	return m.bits.test(int(id.raw() - 1)) or {
		errors.destroy_error(err)
		false
	}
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

struct PagerIdCounter {
mut:
	next u64 = 1
}

const pager_id_counter = PagerIdCounter{}

fn next_pager_id() u64 {
	ptr := unsafe { &u64(&pager_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

fn page_codec_limits(page_size int) codec.Limits {
	return codec.Limits{
		max_frame_bytes:   u64(page_size)
		max_nesting_depth: 1
		max_elements:      page_size
		max_string_bytes:  u64(page_size)
	}
}

fn byte_to_page_kind(v u8) !PageKind {
	return match v {
		1 { PageKind.free_page }
		2 { PageKind.data_page }
		3 { PageKind.index_leaf }
		4 { PageKind.index_internal }
		5 { PageKind.meta_page }
		6 { PageKind.overflow_page }
		else { errors.new_literal(err_corrupt_page, .corrupt, 'invalid page kind in header') }
	}
}

struct RawParsedHeader {
	magic_ok    bool
	version     u16
	kind        u8
	flags       u8
	raw_id      u64
	page_lsn    u64
	payload_len u32
	checksum    u32
}

// Isolated narrow-scalar Result unwraps (no stack resource defers) per mem-narrow-result-leak.
fn parse_page_header_raw(frame []u8, page_size int) !RawParsedHeader {
	mut r := codec.new_reader(frame, .little, page_codec_limits(page_size)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_page, .corrupt, 'invalid page frame')
	}
	m0 := r.read_u8()!
	m1 := r.read_u8()!
	m2 := r.read_u8()!
	m3 := r.read_u8()!
	ver := r.read_u16_le()!
	kind := r.read_u8()!
	flags := r.read_u8()!
	raw_id := r.read_u64_le()!
	page_lsn := r.read_u64_le()!
	payload_len := r.read_u32_le()!
	checksum := r.read_u32_le()!
	return RawParsedHeader{
		magic_ok:    m0 == page_magic[0] && m1 == page_magic[1] && m2 == page_magic[2]
			&& m3 == page_magic[3]
		version:     ver
		kind:        kind
		flags:       flags
		raw_id:      raw_id
		page_lsn:    page_lsn
		payload_len: payload_len
		checksum:    checksum
	}
}

fn encode_page_frame(mut frame []u8, page_size int, id PageId, kind PageKind, lsn u64, payload []u8, checksum_policy codec.ChecksumPolicy) ! {
	if frame.len != page_size || payload.len > page_size - page_header_bytes {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'invalid frame or payload size')
	}
	for i in 0 .. page_size {
		frame[i] = 0
	}
	mut w := codec.new_writer_into(mut frame, .little, page_codec_limits(page_size))!
	w.write_u8(page_magic[0])!
	w.write_u8(page_magic[1])!
	w.write_u8(page_magic[2])!
	w.write_u8(page_magic[3])!
	w.write_u16_le(page_format_version)!
	w.write_u8(u8(kind))!
	has_crc := checksum_policy == .crc32c
	w.write_u8(if has_crc { u8(1) } else { u8(0) })!
	w.write_u64_le(id.raw())!
	w.write_u64_le(lsn)!
	w.write_u32_le(u32(payload.len))!
	w.write_u32_le(u32(0))!
	for i in 0 .. payload.len {
		frame[page_header_bytes + i] = payload[i]
	}
	if has_crc {
		mut st := crc32c_init()
		st = crc32c_update(st, frame[0..28])
		st = crc32c_update(st, frame[32..page_size])
		crc := crc32c_finalize(st)
		frame[28] = u8(crc & u32(0xff))
		frame[29] = u8((crc >> 8) & u32(0xff))
		frame[30] = u8((crc >> 16) & u32(0xff))
		frame[31] = u8((crc >> 24) & u32(0xff))
	}
}

fn verify_page_frame(frame []u8, page_size int, expected_id PageId, checksum_policy codec.ChecksumPolicy) !PageHeader {
	if frame.len != page_size {
		return errors.new_literal(err_corrupt_page, .corrupt, 'truncated page frame')
	}
	raw := parse_page_header_raw(frame, page_size) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_page, .corrupt, 'corrupt page header')
	}
	if !raw.magic_ok || raw.version != page_format_version {
		return errors.new_literal(err_corrupt_page, .corrupt, 'invalid page magic or version')
	}
	kind := byte_to_page_kind(raw.kind)!
	if (raw.flags & ~u8(1)) != 0 {
		return errors.new_literal(err_corrupt_page, .corrupt, 'invalid page flags')
	}
	has_crc := (raw.flags & u8(1)) != 0
	if has_crc != (checksum_policy == .crc32c) {
		return errors.new_literal(err_corrupt_page, .corrupt, 'page checksum policy mismatch')
	}
	if !has_crc && raw.checksum != 0 {
		return errors.new_literal(err_corrupt_page, .corrupt, 'unexpected non-zero checksum')
	}
	if raw.raw_id != expected_id.raw() {
		return errors.new_literal(err_corrupt_page, .corrupt, 'page id mismatch')
	}
	if page_size < page_header_bytes || u64(raw.payload_len) > u64(page_size - page_header_bytes) {
		return errors.new_literal(err_corrupt_page, .corrupt, 'payload length exceeds page capacity')
	}
	if has_crc {
		mut st := crc32c_init()
		st = crc32c_update(st, frame[0..28])
		st = crc32c_update(st, frame[32..page_size])
		computed := crc32c_finalize(st)
		if computed != raw.checksum {
			return errors.new_literal(err_corrupt_page, .corrupt, 'page checksum mismatch')
		}
	}
	return PageHeader{
		page_id:     expected_id
		kind:        kind
		page_lsn:    raw.page_lsn
		payload_len: raw.payload_len
		checksum:    raw.checksum
		has_crc:     has_crc
	}
}

fn is_slot_all_zeros(slot []u8) bool {
	for b in slot {
		if b != 0 {
			return false
		}
	}
	return true
}

fn is_slot_explicit_free_page(slot []u8, page_size int, expected_id PageId, checksum_policy codec.ChecksumPolicy) bool {
	if slot.len != page_size {
		return false
	}
	hdr := verify_page_frame(slot, page_size, expected_id, checksum_policy) or {
		errors.destroy_error(err)
		return false
	}
	return hdr.kind == .free_page
}

// Pager manages fixed-size checksummed page I/O over an OS file or in-memory byte store.
// Single owner; call close() / destroy() idempotently under -gc none.
pub struct Pager {
mut:
	pager_id        u64
	cfg             PagerConfig
	free_map        FreePageMap
	alloc_gens      []u64
	is_mem          bool
	mem_buf         []u8
	scratch         []u8
	file_path       string
	file_len        u64
	fd              i32     = -1
	win_handle      voidptr = unsafe { nil }
	has_fault       bool
	fault           FaultSpec
	fault_read_ops  u64
	fault_write_ops u64
	fault_sync_ops  u64
	reads           u64
	writes          u64
	syncs           u64
	write_epoch     u64
	closed          bool
	initialized     bool
}

fn (mut p Pager) bump_write_epoch() {
	if p.write_epoch == max_u64 || p.write_epoch == 0 {
		p.write_epoch = 0
		return
	}
	p.write_epoch++
}

fn (p &Pager) check_ready() ! {
	if !p.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'pager uninitialized')
	}
	if p.closed {
		return errors.new_literal(err_closed, .closed, 'pager is closed')
	}
}

fn (p &Pager) page_offset(id PageId) !u64 {
	return memory.checked_mul_u64(id.raw() - 1, u64(p.cfg.page_size)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'page offset overflow')
	}
}

fn (mut p Pager) ensure_mem_extent(needed_bytes u64) ! {
	if needed_bytes <= u64(p.mem_buf.len) {
		return
	}
	if needed_bytes > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'memory pager extent overflow')
	}
	mut next_buf := []u8{len: int(needed_bytes), cap: int(needed_bytes)}
	for i in 0 .. p.mem_buf.len {
		next_buf[i] = p.mem_buf[i]
	}
	if p.mem_buf.cap > 0 {
		unsafe { p.mem_buf.free() }
	}
	p.mem_buf = next_buf
}

fn (mut p Pager) write_raw_bytes(offset u64, src []u8) ! {
	end_off := offset + u64(src.len)
	if p.is_mem {
		p.ensure_mem_extent(end_off)!
		for i in 0 .. src.len {
			p.mem_buf[int(offset) + i] = src[i]
		}
		return
	}
	$if !windows {
		file_pwrite_exact_nix(p.fd, src, offset)!
	} $else {
		file_pwrite_exact_win(p.win_handle, src, offset)!
	}
	if end_off > p.file_len {
		p.file_len = end_off
	}
}

fn (mut p Pager) read_raw_bytes(offset u64, mut dst []u8) ! {
	if p.is_mem {
		end_off := offset + u64(dst.len)
		if end_off > u64(p.mem_buf.len) {
			return errors.new_literal(err_corrupt_page, .corrupt, 'unexpected EOF reading memory page')
		}
		for i in 0 .. dst.len {
			dst[i] = p.mem_buf[int(offset) + i]
		}
		return
	}
	$if !windows {
		file_pread_exact_nix(p.fd, mut dst, offset)!
	} $else {
		file_pread_exact_win(p.win_handle, mut dst, offset)!
	}
}

fn (mut p Pager) sync_backing() ! {
	if p.is_mem {
		return
	}
	$if !windows {
		file_sync_nix(p.fd, p.cfg.durability)!
	} $else {
		file_sync_win(p.win_handle)!
	}
}

// open_file opens or creates a file-backed Pager at path.
pub fn open_file(path string, cfg PagerConfig) !Pager {
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file pager config')
	}
	mut fd := i32(-1)
	mut win_h := unsafe { nil }
	mut file_sz := u64(0)
	$if !windows {
		fd, file_sz = file_open_nix(path, cfg.durability == .fsync_full)!
	} $else {
		win_h, file_sz = file_open_win(path)!
	}
	mut ok := false
	defer {
		if !ok {
			$if !windows {
				file_close_nix(fd) or { errors.destroy_error(err) }
			} $else {
				file_close_win(win_h) or { errors.destroy_error(err) }
			}
		}
	}
	max_bytes := memory.checked_mul_u64(cfg.max_pages, u64(cfg.page_size)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'pager size overflow')
	}
	if file_sz > max_bytes {
		return errors.new_literal(err_overflow, .invalid_input, 'existing file exceeds max_pages')
	}
	mut fm := new_free_page_map(int(cfg.max_pages))!
	defer {
		if !ok {
			fm.destroy()
		}
	}
	mut scratch := []u8{len: cfg.page_size, cap: cfg.page_size}
	defer {
		if !ok {
			unsafe { scratch.free() }
		}
	}
	mut alloc_gens := []u64{len: int(cfg.max_pages), cap: int(cfg.max_pages)}
	defer {
		if !ok {
			unsafe { alloc_gens.free() }
		}
	}
	num_slots := int((file_sz + u64(cfg.page_size) - 1) / u64(cfg.page_size))
	for slot in 0 .. num_slots {
		off := u64(slot) * u64(cfg.page_size)
		pid := PageId{
			id: u64(slot + 1)
		}
		if off + u64(cfg.page_size) > file_sz {
			fm.mark_allocated(pid)!
			alloc_gens[slot] = 1
			continue
		}
		$if !windows {
			file_pread_exact_nix(fd, mut scratch, off)!
		} $else {
			file_pread_exact_win(win_h, mut scratch, off)!
		}
		if !is_slot_all_zeros(scratch)
			&& !is_slot_explicit_free_page(scratch, cfg.page_size, pid, cfg.checksum) {
			fm.mark_allocated(pid)!
			alloc_gens[slot] = 1
		}
	}
	ok = true
	return Pager{
		pager_id:    next_pager_id()
		cfg:         cfg
		free_map:    fm
		alloc_gens:  alloc_gens
		is_mem:      false
		mem_buf:     []u8{}
		scratch:     scratch
		file_path:   path.clone()
		file_len:    file_sz
		fd:          fd
		win_handle:  win_h
		write_epoch: 1
		closed:      false
		initialized: true
	}
}

// open_memory opens an in-memory Pager supporting deterministic fault injection.
pub fn open_memory(cfg PagerConfig) !Pager {
	cfg.validate()!
	mut fm := new_free_page_map(int(cfg.max_pages))!
	mut ok := false
	defer {
		if !ok {
			fm.destroy()
		}
	}
	scratch := []u8{len: cfg.page_size, cap: cfg.page_size}
	defer {
		if !ok && scratch.cap > 0 {
			unsafe { scratch.free() }
		}
	}
	alloc_gens := []u64{len: int(cfg.max_pages), cap: int(cfg.max_pages)}
	ok = true
	return Pager{
		pager_id:    next_pager_id()
		cfg:         cfg
		free_map:    fm
		alloc_gens:  alloc_gens
		is_mem:      true
		mem_buf:     []u8{}
		scratch:     scratch
		write_epoch: 1
		closed:      false
		initialized: true
	}
}

// open_memory_from_bytes opens an in-memory Pager initialized from raw page image bytes.
pub fn open_memory_from_bytes(raw []u8, cfg PagerConfig) !Pager {
	cfg.validate()!
	max_bytes := memory.checked_mul_u64(cfg.max_pages, u64(cfg.page_size)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'pager size overflow')
	}
	if u64(raw.len) > max_bytes {
		return errors.new_literal(err_overflow, .invalid_input, 'raw image exceeds max_pages')
	}
	mut fm := new_free_page_map(int(cfg.max_pages))!
	mut ok := false
	defer {
		if !ok {
			fm.destroy()
		}
	}
	mut mem := []u8{len: raw.len, cap: raw.len}
	defer {
		if !ok && mem.cap > 0 {
			unsafe { mem.free() }
		}
	}
	for i in 0 .. raw.len {
		mem[i] = raw[i]
	}
	scratch := []u8{len: cfg.page_size, cap: cfg.page_size}
	defer {
		if !ok && scratch.cap > 0 {
			unsafe { scratch.free() }
		}
	}
	mut alloc_gens := []u64{len: int(cfg.max_pages), cap: int(cfg.max_pages)}
	defer {
		if !ok && alloc_gens.cap > 0 {
			unsafe { alloc_gens.free() }
		}
	}
	num_slots := int((u64(raw.len) + u64(cfg.page_size) - 1) / u64(cfg.page_size))
	for slot in 0 .. num_slots {
		off := u64(slot) * u64(cfg.page_size)
		pid := PageId{
			id: u64(slot + 1)
		}
		if off + u64(cfg.page_size) > u64(raw.len) {
			fm.mark_allocated(pid)!
			alloc_gens[slot] = 1
			continue
		}
		slot_slice := raw[int(off)..int(off) + cfg.page_size]
		if !is_slot_all_zeros(slot_slice)
			&& !is_slot_explicit_free_page(slot_slice, cfg.page_size, pid, cfg.checksum) {
			fm.mark_allocated(pid)!
			alloc_gens[slot] = 1
		}
	}
	ok = true
	return Pager{
		pager_id:    next_pager_id()
		cfg:         cfg
		free_map:    fm
		alloc_gens:  alloc_gens
		is_mem:      true
		mem_buf:     mem
		scratch:     scratch
		write_epoch: 1
		closed:      false
		initialized: true
	}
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
	if !p.initialized {
		return 0
	}
	return u64(p.free_map.allocated_count())
}

// alloc_gen returns the per-slot allocation generation for id (0 if uninitialized or out of bounds).
pub fn (p &Pager) alloc_gen(id PageId) u64 {
	if !p.initialized || p.closed || !id.is_valid() || id.raw() > p.cfg.max_pages {
		return 0
	}
	return p.alloc_gens[int(id.raw() - 1)]
}

// write_epoch returns a strictly monotonic non-zero epoch bumped on every page write, allocation,
// free, fault configuration change, close, or destroy (0 if uninitialized, closed, or exhausted).
pub fn (p &Pager) write_epoch() u64 {
	if !p.initialized || p.closed {
		return 0
	}
	return p.write_epoch
}

// has_active_fault reports whether a deterministic fault specification is currently armed on p.
pub fn (p &Pager) has_active_fault() bool {
	return p.initialized && !p.closed && p.has_fault
}

fn (p &Pager) stat_backing_size() !u64 {
	if p.is_mem {
		return u64(p.mem_buf.len)
	}
	$if !windows {
		return stat_file_size_nix(p.fd)
	} $else {
		return stat_file_size_win(p.win_handle)
	}
}

// is_page_present_on_disk reports whether slot id currently holds non-free data on backing storage,
// even if absent from p's local allocation bitmap (e.g., written by another file-backed Pager).
// Returns false for unallocated in-memory slots, beyond-EOF slots, all-zero slots, and explicit
// .free_page slots; fails closed (returns true) if OS stat/read errors prevent proving absence.
pub fn (mut p Pager) is_page_present_on_disk(id PageId) bool {
	if !p.initialized || p.closed || !id.is_valid() {
		return false
	}
	if p.is_mem {
		return p.free_map.is_allocated(id)
	}
	off := p.page_offset(id) or {
		errors.destroy_error(err)
		return true
	}
	live_sz := p.stat_backing_size() or {
		errors.destroy_error(err)
		return true
	}
	if off >= live_sz {
		return false
	}
	if live_sz - off < u64(p.cfg.page_size) {
		return true
	}
	$if !windows {
		file_pread_exact_nix(p.fd, mut p.scratch, off) or {
			errors.destroy_error(err)
			return true
		}
	} $else {
		file_pread_exact_win(p.win_handle, mut p.scratch, off) or {
			errors.destroy_error(err)
			return true
		}
	}
	if is_slot_all_zeros(p.scratch)
		|| is_slot_explicit_free_page(p.scratch, p.cfg.page_size, id, p.cfg.checksum) {
		return false
	}
	return true
}

// is_file_backed reports whether p is backed by an OS file rather than an in-memory byte buffer.
pub fn (p &Pager) is_file_backed() bool {
	return p.initialized && !p.is_mem
}

// raw_size_bytes returns the current raw byte extent of the backing image.
pub fn (p &Pager) raw_size_bytes() u64 {
	if !p.initialized {
		return 0
	}
	if p.is_mem {
		return u64(p.mem_buf.len)
	}
	return p.file_len
}

// stats returns descriptive Pager counters.
pub fn (p &Pager) stats() PagerStats {
	return PagerStats{
		page_size:       p.cfg.page_size
		allocated_pages: p.page_count()
		max_pages:       p.cfg.max_pages
		reads:           p.reads
		writes:          p.writes
		syncs:           p.syncs
		closed:          p.closed
	}
}

// copy_raw_bytes_into copies the raw backing image into dst, failing atomically if dst is too small.
pub fn (p &Pager) copy_raw_bytes_into(mut dst []u8) !int {
	p.check_ready()!
	sz := p.raw_size_bytes()
	if u64(dst.len) < sz {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small')
	}
	if sz == 0 {
		return 0
	}
	if p.is_mem {
		for i in 0 .. int(sz) {
			dst[i] = p.mem_buf[i]
		}
		return int(sz)
	}
	mut sub := unsafe { dst[0..int(sz)] }
	$if !windows {
		file_pread_exact_nix(p.fd, mut sub, 0)!
	} $else {
		file_pread_exact_win(p.win_handle, mut sub, 0)!
	}
	return int(sz)
}

// set_fault installs a deterministic fault specification for subsequent I/O operations.
pub fn (mut p Pager) set_fault(spec FaultSpec) ! {
	p.check_ready()!
	spec.validate()!
	p.fault = spec
	p.has_fault = true
	p.fault_read_ops = 0
	p.fault_write_ops = 0
	p.fault_sync_ops = 0
	p.bump_write_epoch()
}

// clear_fault removes any active fault specification.
pub fn (mut p Pager) clear_fault() {
	p.has_fault = false
	p.fault = FaultSpec{}
	p.fault_read_ops = 0
	p.fault_write_ops = 0
	p.fault_sync_ops = 0
	if p.initialized {
		p.bump_write_epoch()
	}
}

fn (mut p Pager) write_scratch_with_faults(off u64) ! {
	p.writes++
	p.bump_write_epoch()
	p.fault_write_ops++
	if p.has_fault
		&& (p.fault.kind == .disk_full || p.fault.kind == .io_write_error || p.fault.kind == .torn_write)
		&& p.fault_write_ops >= p.fault.after_ops {
		f := p.fault
		if f.lifetime == .one_shot {
			p.clear_fault()
		}
		match f.kind {
			.disk_full {
				return errors.new_literal(err_disk_full, .limit_exceeded, 'injected disk_full fault')
			}
			.io_write_error {
				return errors.new_literal(err_io_failed, .unavailable, 'injected io_write_error fault')
			}
			.torn_write {
				n := if f.torn_bytes < p.cfg.page_size { f.torn_bytes } else { p.cfg.page_size }
				if n > 0 {
					p.write_raw_bytes(off, p.scratch[0..n])!
				}
				return errors.new_literal(err_io_failed, .unavailable, 'injected torn_write fault')
			}
			else {}
		}
	}
	p.write_raw_bytes(off, p.scratch[0..p.cfg.page_size])!
	if p.cfg.durability == .fsync_data || p.cfg.durability == .fsync_full {
		p.sync()!
	}
}

fn (mut p Pager) write_frame_params(id PageId, kind PageKind, lsn u64, payload []u8) ! {
	p.check_ready()!
	if !p.is_page_allocated(id) {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page is not allocated')
	}
	if kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page kind must not be unset')
	}
	encode_page_frame(mut p.scratch, p.cfg.page_size, id, kind, lsn, payload, p.cfg.checksum)!
	off := p.page_offset(id)!
	p.write_scratch_with_faults(off)!
}

// allocate_page reserves the lowest free page slot and initializes an empty valid header.
pub fn (mut p Pager) allocate_page(kind PageKind) !PageId {
	p.check_ready()!
	if kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page kind must not be unset')
	}
	id := p.free_map.allocate()!
	p.bump_write_epoch()
	p.write_frame_params(id, kind, 0, []u8{}) or {
		p.free_map.release(id) or { errors.destroy_error(err) }
		return err
	}
	p.alloc_gens[int(id.raw() - 1)]++
	return id
}

// ensure_allocated ensures a specific PageId is allocated (for WAL redo recovery).
// Fails closed if id exceeds max_pages or kind is .unset; idempotent if already allocated.
pub fn (mut p Pager) ensure_allocated(id PageId, kind PageKind) ! {
	p.check_ready()!
	if !id.is_valid() || id.raw() > p.cfg.max_pages {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page id out of bounds')
	}
	if kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page kind must not be unset')
	}
	if p.free_map.is_allocated(id) {
		return
	}
	p.free_map.mark_allocated(id)!
	p.bump_write_epoch()
	p.write_frame_params(id, kind, 0, []u8{}) or {
		p.free_map.release(id) or { errors.destroy_error(err) }
		return err
	}
	p.alloc_gens[int(id.raw() - 1)]++
}

// free_page releases an allocated page slot back to the free bitmap.
pub fn (mut p Pager) free_page(id PageId) ! {
	p.check_ready()!
	if !id.is_valid() || id.raw() > p.cfg.max_pages {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page id out of bounds')
	}
	if !p.free_map.is_allocated(id) {
		return errors.new_literal(err_double_free, .conflict, 'page is already free')
	}
	off := p.page_offset(id)!
	p.bump_write_epoch()
	if p.cfg.zero_on_free {
		for i in 0 .. p.cfg.page_size {
			p.scratch[i] = 0
		}
		raw_sz := p.raw_size_bytes()
		if off < raw_sz {
			p.write_scratch_with_faults(off)!
		}
	} else {
		encode_page_frame(mut p.scratch, p.cfg.page_size, id, .free_page, 0, []u8{},
			p.cfg.checksum)!
		p.write_scratch_with_faults(off)!
	}
	p.free_map.release(id)!
	p.alloc_gens[int(id.raw() - 1)]++
}

// is_page_allocated reports whether id is currently allocated in p.
pub fn (p &Pager) is_page_allocated(id PageId) bool {
	if !p.initialized || p.closed {
		return false
	}
	return p.free_map.is_allocated(id)
}

fn (mut p Pager) read_raw_frame(id PageId, mut dst []u8) ! {
	p.check_ready()!
	if !p.is_page_allocated(id) {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page is not allocated')
	}
	off := p.page_offset(id)!
	p.reads++
	p.fault_read_ops++
	if p.has_fault && p.fault.kind == .io_read_error && p.fault_read_ops >= p.fault.after_ops {
		if p.fault.lifetime == .one_shot {
			p.clear_fault()
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected io_read_error fault')
	}
	p.read_raw_bytes(off, mut dst)!
	if p.has_fault && p.fault.kind == .corrupt_byte && p.fault_read_ops >= p.fault.after_ops {
		f := p.fault
		if f.lifetime == .one_shot {
			p.clear_fault()
		}
		if f.corrupt_offset >= 0 && f.corrupt_offset < dst.len {
			dst[f.corrupt_offset] ^= f.corrupt_mask
		}
	}
}

// read_page reads and validates a fixed-size page from backing storage.
pub fn (mut p Pager) read_page(id PageId) !Page {
	p.check_ready()!
	mut frame := []u8{len: p.cfg.page_size, cap: p.cfg.page_size}
	p.read_raw_frame(id, mut frame) or {
		unsafe { frame.free() }
		return err
	}
	hdr := verify_page_frame(frame, p.cfg.page_size, id, p.cfg.checksum) or {
		unsafe { frame.free() }
		return err
	}
	return Page{
		id:          id
		kind:        hdr.kind
		lsn_val:     hdr.page_lsn
		pg_size:     p.cfg.page_size
		payload_len: int(hdr.payload_len)
		buf:         frame
		initialized: true
	}
}

// read_page_into reads a validated page payload into caller-supplied dst without allocating.
pub fn (mut p Pager) read_page_into(id PageId, mut dst []u8) !PageHeader {
	p.check_ready()!
	p.read_raw_frame(id, mut p.scratch)!
	hdr := verify_page_frame(p.scratch, p.cfg.page_size, id, p.cfg.checksum)!
	if dst.len < int(hdr.payload_len) {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small')
	}
	for i in 0 .. int(hdr.payload_len) {
		dst[i] = p.scratch[page_header_bytes + i]
	}
	return hdr
}

// write_page serializes, checksums, and persists page according to PagerConfig.durability.
pub fn (mut p Pager) write_page(page &Page) ! {
	p.check_ready()!
	if !page.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'page uninitialized')
	}
	if page.pg_size != p.cfg.page_size {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page size mismatch')
	}
	p.write_frame_params(page.id, page.kind, page.lsn_val, page.payload_view())!
}

// write_page_checked enforces WAL-before-page ordering (page.lsn <= durable_wal_lsn) before writing.
pub fn (mut p Pager) write_page_checked(page &Page, durable_wal_lsn u64) ! {
	p.check_ready()!
	if !page.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'page uninitialized')
	}
	if page.pg_size != p.cfg.page_size {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page size mismatch')
	}
	if page.lsn_val > durable_wal_lsn {
		return errors.new_literal(err_wal_order_violation, .conflict, 'page lsn exceeds durable wal lsn')
	}
	p.write_page(page)!
}

// sync executes the explicit OS persistence barrier for the pager backing file.
pub fn (mut p Pager) sync() ! {
	p.check_ready()!
	p.syncs++
	p.fault_sync_ops++
	if p.has_fault && p.fault.kind == .io_sync_error && p.fault_sync_ops >= p.fault.after_ops {
		if p.fault.lifetime == .one_shot {
			p.clear_fault()
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected io_sync_error fault')
	}
	p.sync_backing()!
}

// inspect_file_mapped maps a file-backed Pager read-only for the duration of cb, then unmaps
// deterministically before returning so no mapping outlives pager mutations or Windows closes.
pub fn (p &Pager) inspect_file_mapped(fallback mapped.FallbackMode, cb MappedInspectFn, user_data voidptr) ! {
	p.check_ready()!
	if p.is_mem || p.file_path == '' {
		return errors.new_literal(err_invalid_config, .invalid_input, 'memory pager cannot be file-mapped')
	}
	if fallback == .unset || voidptr(cb) == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid mapped inspect arguments')
	}
	mut m := mapped.open_with_options(p.file_path, mapped.OpenOptions{
		access:   .read_only
		fallback: fallback
	})!
	defer {
		m.close()
	}
	v := m.view(0, m.len())!
	cb(v, user_data)!
}

// close flushes and closes the underlying OS file descriptor idempotently.
pub fn (mut p Pager) close() ! {
	if !p.initialized || p.closed {
		p.closed = true
		return
	}
	p.closed = true
	p.bump_write_epoch()
	if !p.is_mem {
		$if !windows {
			if p.fd >= 0 {
				fd := p.fd
				p.fd = -1
				file_close_nix(fd)!
			}
		} $else {
			if p.win_handle != unsafe { nil } && p.win_handle != voidptr(-1) {
				h := p.win_handle
				p.win_handle = unsafe { nil }
				file_close_win(h)!
			}
		}
	}
}

// destroy closes the pager and releases all owned heap memory idempotently under -gc none.
pub fn (mut p Pager) destroy() {
	if !p.initialized {
		p.closed = true
		return
	}
	p.close() or { errors.destroy_error(err) }
	p.initialized = false
	p.write_epoch = 0
	p.free_map.destroy()
	if p.alloc_gens.cap > 0 {
		unsafe { p.alloc_gens.free() }
	}
	p.alloc_gens = []u64{}
	if p.mem_buf.cap > 0 {
		if p.cfg.zero_on_free {
			memory.zeroize_bytes(mut p.mem_buf)
		}
		unsafe { p.mem_buf.free() }
	}
	p.mem_buf = []u8{}
	if p.scratch.cap > 0 {
		memory.zeroize_bytes(mut p.scratch)
		unsafe { p.scratch.free() }
	}
	p.scratch = []u8{}
	if p.file_path.len > 0 {
		unsafe { p.file_path.free() }
		p.file_path = ''
	}
	p.file_len = 0
}
