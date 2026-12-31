module mvcc

import base.errors

pub const err_invalid_recovery_pin = 40511

// RecoveryPin protects an exact historical epoch on one open MVCC store.
pub struct RecoveryPin {
	sid u64
	id  u64
	ts  u64
}

struct RecoveryValue {
	ts  u64
	val []u8
}

struct RecoveryEpoch {
mut:
	refs   int
	values []RecoveryValue
}

fn (mut e RecoveryEpoch) destroy() {
	if e.values.cap > 0 {
		unsafe { e.values.free() }
	}
	e.values = []RecoveryValue{}
}

fn (c &VersionChain) recovery_value(ts u64) RecoveryValue {
	mut lo := 0
	mut hi := c.versions.len
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if c.versions[mid].ts_val > ts {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == c.versions.len || c.versions[lo].del {
		return RecoveryValue{}
	}
	return RecoveryValue{
		ts:  c.versions[lo].ts_val
		val: c.versions[lo].val
	}
}

fn (st &MvccState) check_recovery_ts(ts u64) ! {
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'mvcc store is closed')
	}
	if ts < st.compacted_horizon || ts > st.visible_ts {
		return errors.new_literal(err_invalid_horizon, .invalid_input, 'recovery timestamp outside retained history')
	}
}

// pin_recovery_epoch indexes historical values by record slot. Vacuum keeps
// any version referenced by the index alive until its last pin is released.
// Up to max_active_snapshots recovery pins may be active, independently of snapshots.
pub fn (mut s MvccStore) pin_recovery_epoch(ts u64) !RecoveryPin {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	st.check_recovery_ts(ts)!
	if st.recovery_pins.len >= st.cfg.max_active_snapshots || st.next_recovery_id == max_u64 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'recovery pin limit exceeded')
	}
	if st.recovery_pins.cap == 0 {
		st.recovery_pins = []PinEntry{cap: st.cfg.max_active_snapshots}
	}
	if mut epoch := st.recovery_epochs[ts] {
		epoch.refs++
		st.recovery_epochs[ts] = epoch
	} else {
		mut values := []RecoveryValue{len: st.records.len}
		for i, rec in st.records {
			if rec != unsafe { nil } && rec.alive {
				values[i] = rec.chain.recovery_value(ts)
			}
		}
		st.recovery_epochs[ts] = RecoveryEpoch{
			refs:   1
			values: values
		}
	}
	id := st.next_recovery_id
	st.next_recovery_id++
	st.recovery_pins << PinEntry{ id: id, ts: ts }
	return RecoveryPin{
		sid: st.sid
		id:  id
		ts:  ts
	}
}

// unpin_recovery_epoch releases one registration, rejecting stale and foreign tokens.
pub fn (mut s MvccStore) unpin_recovery_epoch(pin RecoveryPin) ! {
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
	if pin.sid != st.sid || pin.id == 0 || !remove_pin_by_id(mut st.recovery_pins, pin.id) {
		return errors.new_literal(err_invalid_recovery_pin, .invalid_input, 'invalid recovery pin')
	}
	mut epoch := st.recovery_epochs[pin.ts]
	if epoch.refs == 1 {
		st.recovery_epochs.delete(pin.ts)
		epoch.destroy()
	} else {
		epoch.refs--
		st.recovery_epochs[pin.ts] = epoch
	}
}

// get_at_epoch clones the value visible at ts. A pinned epoch avoids version-chain
// traversal; unpinned reads within retained history search the chain.
pub fn (mut s MvccStore) get_at_epoch(key []u8, ts u64) !MvccReadResult {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'mvcc store is uninitialized')
	}
	if key.len == 0 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key must not be empty')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	st.check_recovery_ts(ts)!
	slot := st.find_key_idx(key)
	mut value := RecoveryValue{}
	if slot >= 0 {
		if epoch := st.recovery_epochs[ts] {
			if slot < epoch.values.len {
				value = epoch.values[slot]
			}
		} else {
			value = st.records[slot].chain.recovery_value(ts)
		}
	}
	return MvccReadResult{
		found:       value.ts != 0
		ts:          value.ts
		val:         clone_bytes(value.val)
		initialized: true
	}
}
