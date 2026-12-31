module storage

import base.errors
import storage.mvcc
import storage.pages

// RecoveryPin protects a historical epoch on one open Store instance.
pub struct RecoveryPin {
	token mvcc.RecoveryPin
}

fn (st &StoreState) check_recovery_ready() ! {
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'store is closed')
	}
	if st.fenced {
		return errors.new_literal(err_fenced, .unavailable, 'store is fenced')
	}
}

fn map_recovery_err(err IError) IError {
	if errors.code_of(err) == mvcc.err_invalid_horizon {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_horizon, .invalid_input, 'timestamp outside retained history')
	}
	return map_mvcc_err(err)
}

// pin_recovery_epoch registers ts against vacuum until released or the Store closes.
pub fn (mut s Store) pin_recovery_epoch(ts u64) !RecoveryPin {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	st.check_recovery_ready()!
	if ts < st.recovery_baseline_ts {
		return errors.new_literal(err_invalid_horizon, .invalid_input, 'recovery timestamp predates reopened history')
	}
	token := st.mvcc_store.pin_recovery_epoch(ts) or { return map_recovery_err(err) }
	return RecoveryPin{
		token: token
	}
}

// unpin_recovery_epoch releases a live pin exactly once, even if the Store is fenced.
pub fn (mut s Store) unpin_recovery_epoch(pin RecoveryPin) ! {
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
	st.mvcc_store.unpin_recovery_epoch(pin.token) or { return map_mvcc_err(err) }
}

// get_at returns the committed value as of ts, or a not-found result for a
// tombstone or absent key. Pinned epochs do not require a version-chain search.
pub fn (mut s Store) get_at(key []u8, ts u64) !GetResult {
	if !s.initialized || s.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'store is uninitialized')
	}
	mut st := s.state
	st.mtx.lock()
	defer {
		st.mtx.unlock()
	}
	st.check_recovery_ready()!
	if key.len == 0 || key.len > st.cfg.max_key_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key length')
	}
	if ts < st.recovery_baseline_ts {
		return errors.new_literal(err_invalid_horizon, .invalid_input, 'recovery timestamp predates reopened history')
	}
	mut res := st.mvcc_store.get_at_epoch(key, ts) or { return map_recovery_err(err) }
	defer {
		res.destroy()
	}
	return GetResult{
		found:       res.is_found()
		val:         clone_bytes(res.value_view())
		initialized: true
	}
}

// commit_with_bitmap_diff reports the exact WAL page targets of this commit.
// Physical B+tree and superblock pages are written later by Store.checkpoint.
// The caller owns the returned diff and must destroy it.
pub fn (mut tx Transaction) commit_with_bitmap_diff() !(u64, pages.PageBitmapDiff) {
	mut diff := pages.new_page_bitmap_diff(kvtx_wal_page_id) or { return map_pager_err(err) }
	ts := tx.commit_internal(true, mut diff) or {
		diff.destroy()
		return err
	}
	return ts, diff
}
