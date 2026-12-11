// Module wal implements the V6 storage.log surface (named wal to avoid shadowing vlib/log):
// transactional Write-Ahead Logging with 72-byte header-CRC32C SWAL framing (u32 image lengths
// supporting full 65536-byte pages), WAL-before-page enforcement, strict 2PL page ownership
// for sound ARIES repeat-history redo + CLR undo, safe active-tx/dirty-page checkpointing,
// and WAL-bound thread-safe CommitGroup.
// Layer 1: depends on storage.pages only internally.
module wal

import base.context as bctx
import base.errors
import codec
import memory
import storage.pages

// Binary framing constants for WLHD file header and SWAL records.
pub const wal_file_header_magic = [u8(`W`), `L`, `H`, `D`]!
pub const wal_magic = [u8(`S`), `W`, `A`, `L`]!
pub const wal_format_version = u16(1)
pub const wal_file_header_bytes = 36
pub const wal_header_bytes = 72
pub const wal_trailer_bytes = 4
pub const wal_overhead_bytes = 76

// Local stable error codes for module storage.wal (40300..40399).
pub const err_invalid_config = 40301
pub const err_uninitialized = 40302
pub const err_closed = 40303
pub const err_corrupt_record = 40304
pub const err_limit_exceeded = 40305
pub const err_checkpoint_unsafe = 40306
pub const err_wal_order_violation = 40307
pub const err_io_failed = 40308
pub const err_invalid_tx = 40309
pub const err_canceled = 40310
pub const err_deadline_exceeded = 40311
pub const err_buffer_too_small = 40312
pub const err_page_locked = 40313
pub const err_invalid_context = 40314

// Lsn is a monotonically increasing Log Sequence Number (0 = invalid/none).
pub struct Lsn {
	val u64
}

// new_lsn constructs a validated positive Lsn.
pub fn new_lsn(val u64) !Lsn {
	if val == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'lsn must be >= 1')
	}
	return Lsn{
		val: val
	}
}

// raw returns the underlying numeric LSN (0 if invalid).
pub fn (l Lsn) raw() u64 {
	return l.val
}

// is_valid reports whether l is a positive LSN.
pub fn (l Lsn) is_valid() bool {
	return l.val > 0
}

// WalRecordKind classifies framed transactional WAL records.
pub enum WalRecordKind {
	unset
	tx_begin
	page_write
	tx_commit
	tx_abort
	clr
	checkpoint_begin
	checkpoint_end
}

// WalRecoveryPolicy selects handling of torn trailing WAL frames at EOF.
// Mid-log corruption ALWAYS fails closed. Zero value .unset fails closed.
pub enum WalRecoveryPolicy {
	unset
	strict_fail
	truncate_corrupt_tail
}

// WalConfig configures durability, checksum, recovery policy, and byte ceilings.
// Note: max_record_bytes caps (before_image.len + after_image.len) per WAL record;
// max_wal_bytes caps total WAL bytes including the 36-byte WLHD header and record framing.
pub struct WalConfig {
pub:
	durability       pages.DurabilityMode
	checksum         codec.ChecksumPolicy
	recovery         WalRecoveryPolicy
	max_record_bytes u64
	max_wal_bytes    u64
}

// validate verifies that all WalConfig policies and bounds are explicitly set.
pub fn (c WalConfig) validate() ! {
	if c.durability == .unset || c.checksum == .unset || c.recovery == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'wal policies must not be unset')
	}
	overhead := u64(wal_file_header_bytes + wal_overhead_bytes)
	if c.max_record_bytes == 0 || c.max_wal_bytes == 0
		|| c.max_record_bytes > u64(max_int) - overhead {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid wal byte limits')
	}
	min_wal := memory.checked_add_u64(c.max_record_bytes, overhead) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'wal record size overflow')
	}
	if c.max_wal_bytes < min_wal {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_wal_bytes smaller than header plus single record')
	}
}

// PageWriteDesc describes a physical whole-page modification recorded in SWAL.
// Explicitly distinguishes an empty allocated page (before_existed == true, before_image.len == 0)
// from a newly allocated page (before_existed == false).
pub struct PageWriteDesc {
pub:
	page_id        pages.PageId
	page_kind      pages.PageKind
	before_existed bool
	before_image   []u8
	after_image    []u8
}

// CheckpointRecord summarizes a completed safe checkpoint operation.
pub struct CheckpointRecord {
pub:
	checkpoint_lsn Lsn
	next_lsn       Lsn
	truncated_recs u64
	remaining_recs u64
}

// RecoveryStats summarizes one idempotent ARIES-style repeat-history redo and CLR undo pass.
pub struct RecoveryStats {
pub:
	records_scanned      u64
	committed_txs        u64
	aborted_txs          u64
	redo_applied         u64
	redo_skipped_idemp   u64
	undo_applied         u64
	clrs_written         u64
	truncated_tail_bytes u64
	had_corrupt_tail     bool
}

// Wal is a single-owner Write-Ahead Log; call close() / destroy() idempotently under -gc none.
pub struct Wal {
mut:
	wid         u64
	cfg         WalConfig
	closed      bool
	initialized bool
}

// open_file opens or creates a file-backed Wal at path (wal_id == 0 assigns a fresh ID on create;
// non-zero expected_wal_id enforces stream-to-store identity binding on reopen).
pub fn open_file(path string, expected_wal_id u64, cfg WalConfig) !Wal {
	_ = expected_wal_id
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file wal config')
	}
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory creates an in-memory Wal supporting deterministic fault injection.
pub fn open_memory(cfg WalConfig) !Wal {
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory_from_bytes opens an in-memory Wal from raw bytes, validating/recovering per policy.
pub fn open_memory_from_bytes(raw []u8, expected_wal_id u64, cfg WalConfig) !Wal {
	_ = raw
	_ = expected_wal_id
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// id returns the persistent wal_id stored in the WLHD header.
pub fn (w &Wal) id() u64 {
	return w.wid
}

// durability returns the WAL's configured DurabilityMode.
pub fn (w &Wal) durability() pages.DurabilityMode {
	return w.cfg.durability
}

// last_lsn returns the highest appended LSN (Lsn{0} when empty).
pub fn (w &Wal) last_lsn() Lsn {
	return Lsn{}
}

// next_lsn returns the monotonic LSN that will be assigned to the next appended record.
pub fn (w &Wal) next_lsn() Lsn {
	return Lsn{}
}

// durable_lsn returns the highest LSN flushed to the configured durability barrier.
pub fn (w &Wal) durable_lsn() Lsn {
	return Lsn{}
}

// checkpoint_lsn returns the latest durable checkpoint floor LSN.
pub fn (w &Wal) checkpoint_lsn() Lsn {
	return Lsn{}
}

// active_tx_count returns the number of currently uncommitted transactions tracked in w.
pub fn (w &Wal) active_tx_count() int {
	return 0
}

// min_active_lsn returns the earliest first_lsn among active uncommitted transactions (0 if none).
pub fn (w &Wal) min_active_lsn() u64 {
	return 0
}

// size_bytes returns the valid WAL size in bytes (including WLHD header).
pub fn (w &Wal) size_bytes() u64 {
	return 0
}

// copy_raw_bytes_into copies the raw WAL bytes into dst, failing atomically if dst is too small.
pub fn (w &Wal) copy_raw_bytes_into(mut dst []u8) !int {
	_ = dst
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// set_fault installs a deterministic fault specification on w.
pub fn (mut w Wal) set_fault(spec pages.FaultSpec) ! {
	spec.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// clear_fault clears any active fault specification on w.
pub fn (mut w Wal) clear_fault() {}

// append_begin appends a tx_begin record for tx_id and returns its assigned LSN.
pub fn (mut w Wal) append_begin(tx_id u64) !Lsn {
	_ = tx_id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// append_page_write appends a page_write record carrying explicit page kind, existence flag,
// and u32-lengthed before/after images. Enforces strict 2PL page ownership across active txs
// (fails with err_page_locked if another active tx already holds page_id).
pub fn (mut w Wal) append_page_write(tx_id u64, desc PageWriteDesc) !Lsn {
	_ = tx_id
	_ = desc
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// append_commit appends a tx_commit record for tx_id and releases its WAL page locks.
pub fn (mut w Wal) append_commit(tx_id u64) !Lsn {
	_ = tx_id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// append_abort appends a tx_abort record for tx_id and releases its WAL page locks.
pub fn (mut w Wal) append_abort(tx_id u64) !Lsn {
	_ = tx_id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// flush_to persists and syncs WAL records up to target according to WalConfig.durability.
pub fn (mut w Wal) flush_to(target Lsn) ! {
	_ = target
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// verify_page_flush_allowed enforces WAL-before-page ordering (page_lsn <= durable_lsn).
pub fn (w &Wal) verify_page_flush_allowed(page_lsn Lsn) ! {
	_ = page_lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// checkpoint syncs pager and advances the WAL floor to retain_from_lsn (retaining all records
// with lsn >= retain_from_lsn and persisting next_lsn in WLHD so LSNs never regress).
// Fails closed with err_checkpoint_unsafe if retain_from_lsn > durable_lsn, exceeds any active
// tx's first_lsn, or exceeds min_dirty_page_lsn (when min_dirty_page_lsn > 0).
pub fn (mut w Wal) checkpoint(ctx &bctx.Context, mut pager pages.Pager, retain_from_lsn Lsn, min_dirty_page_lsn u64) !CheckpointRecord {
	_ = ctx
	_ = pager
	_ = retain_from_lsn
	_ = min_dirty_page_lsn
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// close closes w and its underlying OS descriptor idempotently.
pub fn (mut w Wal) close() ! {
	w.closed = true
}

// destroy closes w and frees all owned heap memory idempotently under -gc none.
pub fn (mut w Wal) destroy() {
	w.closed = true
	w.initialized = false
}

// recover runs idempotent 3-phase ARIES recovery (Analysis -> Repeat-History Redo of all
// page_write and CLR records -> Reverse-LSN Undo with forced CLRs before page restores).
// Honors ctx cancellation/deadlines between records.
pub fn recover(ctx &bctx.Context, mut w Wal, mut pager pages.Pager) !RecoveryStats {
	_ = ctx
	_ = w
	_ = pager
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// CommitGroupConfig configures a WAL-bound thread-safe group-commit coordinator.
pub struct CommitGroupConfig {
pub:
	max_batch_size      int
	required_durability pages.DurabilityMode
}

// validate verifies CommitGroupConfig batch size and explicit durability tier.
pub fn (c CommitGroupConfig) validate() ! {
	if c.max_batch_size <= 0 || c.required_durability == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid commit group config')
	}
}

// TicketStatus explicitly distinguishes pending, confirmed durable, definitely failed,
// and uncertain (written to OS buffer, sync failed pending recovery) commit outcomes.
pub enum TicketStatus {
	unset
	pending
	durable
	failed
	uncertain
}

// CommitTicket is an opaque group-bound identifier returned by CommitGroup.enqueue.
pub struct CommitTicket {
	group_id  u64
	ticket_id u64
	tx_id     u64
	valid     bool
}

// tx_id returns the transaction identifier carried by t.
pub fn (t CommitTicket) tx_id() u64 {
	return t.tx_id
}

// is_valid reports whether t is a non-zero ticket handle.
pub fn (t CommitTicket) is_valid() bool {
	return t.valid && t.group_id > 0 && t.ticket_id > 0 && t.tx_id > 0
}

// TicketOutcome reports the explicit status and assigned commit LSN (when durable) of a ticket.
pub struct TicketOutcome {
pub:
	status     TicketStatus
	commit_lsn Lsn
	error_code int
}

// GroupCommitReport summarizes one batched durable CommitGroup.flush execution.
pub struct GroupCommitReport {
pub:
	batch_size int
	max_lsn    Lsn
	durable    bool
}

// CommitGroup batches concurrent commit requests for one bound Wal so acknowledgment occurs
// strictly after the required durability barrier succeeds.
// Thread-safe via ref-counted internal state; only the single owner of Wal invokes flush().
pub struct CommitGroup {
mut:
	initialized bool
}

// new_commit_group constructs a CommitGroup bound to w.id(), failing closed if w's durability
// tier is weaker than cfg.required_durability.
pub fn new_commit_group(w &Wal, cfg CommitGroupConfig) !CommitGroup {
	_ = w
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// clone_handle acquires a thread-safe ref-counted handle to the same CommitGroup.
pub fn (mut g CommitGroup) clone_handle() !CommitGroup {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// enqueue registers commit-ready tx_id for the next batched durable flush.
pub fn (mut g CommitGroup) enqueue(tx_id u64) !CommitTicket {
	_ = tx_id
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// flush validates all pending tickets against w (bound wal_id, active tx state, capacity),
// appends commit records, and executes the durability barrier. Preflight failure marks all
// tickets .failed atomically with 0 WAL writes; sync failure marks tickets .uncertain (never durable).
pub fn (mut g CommitGroup) flush(ctx &bctx.Context, mut w Wal) !GroupCommitReport {
	_ = ctx
	_ = w
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// ticket_status returns the explicit TicketOutcome for ticket, rejecting cross-group tickets.
pub fn (g &CommitGroup) ticket_status(ticket CommitTicket) !TicketOutcome {
	_ = ticket
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// is_ticket_durable reports whether ticket reached TicketStatus.durable.
pub fn (g &CommitGroup) is_ticket_durable(ticket CommitTicket) bool {
	_ = ticket
	return false
}

// pending_count returns the number of queued tickets awaiting flush.
pub fn (g &CommitGroup) pending_count() int {
	return 0
}

// close marks the CommitGroup closed idempotently (pending un-flushed tickets transition to .failed).
pub fn (mut g CommitGroup) close() ! {}

// destroy releases this handle's reference idempotently under -gc none.
pub fn (mut g CommitGroup) destroy() {
	g.initialized = false
}
