module pages

import base.errors
import collections.bitset

// PageBitmap is a bounded, single-owner bitset of 1-based page IDs.
// An optional dirty mask records writes separately from page presence.
pub struct PageBitmap {
mut:
	present bitset.BitSet
	dirty   bitset.BitSet
}

// new_page_bitmap makes an empty bitmap over 1..max_pages (inclusive).
pub fn new_page_bitmap(max_pages u32) !PageBitmap {
	if max_pages == 0 || u64(max_pages) > u64(max_int) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid page bitmap capacity')
	}
	return PageBitmap{
		present: bitset.new_bit_set(int(max_pages))!
	}
}

// set records page presence without recording a write.
pub fn (mut b PageBitmap) set(page_id PageId) ! {
	if !b.present.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'page bitmap is uninitialized')
	}
	if !page_id.is_valid() || page_id.raw() > u64(b.present.universe()) {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'page outside bitmap')
	}
	b.present.set(int(page_id.raw() - 1))!
}

// mark_dirty records a write to a present page in the after bitmap.
pub fn (mut b PageBitmap) mark_dirty(page_id PageId) ! {
	if !b.is_set(page_id) {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'cannot dirty an absent page')
	}
	if !b.dirty.is_valid() {
		b.dirty = bitset.new_bit_set(b.present.universe())!
	}
	b.dirty.set(int(page_id.raw() - 1))!
}

// is_set reports presence; invalid IDs and uninitialized bitmaps return false.
pub fn (b &PageBitmap) is_set(page_id PageId) bool {
	if !page_id.is_valid() || page_id.raw() > u64(b.present.universe()) {
		return false
	}
	return b.present.test(int(page_id.raw() - 1)) or {
		errors.destroy_error(err)
		false
	}
}

// bit_count returns the number of present pages.
pub fn (b &PageBitmap) bit_count() int {
	return b.present.count()
}

// touched_page_ids_into writes present page IDs in ascending order.
// A short destination is unchanged.
pub fn (b &PageBitmap) touched_page_ids_into(mut dst []u32) !int {
	if !b.present.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'page bitmap is uninitialized')
	}
	if dst.len < b.bit_count() {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'page ID destination too small')
	}
	mut it := b.present.iter()
	mut count := 0
	for {
		idx := it.next() or { break }
		dst[count] = u32(idx + 1)
		count++
	}
	return count
}

// destroy releases both bitsets idempotently.
pub fn (mut b PageBitmap) destroy() {
	b.present.destroy()
	b.dirty.destroy()
}

// PageBitmapDiff owns three disjoint page sets. Call destroy once per owner.
pub struct PageBitmapDiff {
pub mut:
	allocated PageBitmap
	dirtied   PageBitmap
	freed     PageBitmap
}

// new_page_bitmap_diff constructs three empty sets over the same page universe.
pub fn new_page_bitmap_diff(max_pages u32) !PageBitmapDiff {
	mut diff := PageBitmapDiff{}
	diff.allocated = new_page_bitmap(max_pages)!
	diff.dirtied = new_page_bitmap(max_pages) or {
		diff.destroy()
		return err
	}
	diff.freed = new_page_bitmap(max_pages) or {
		diff.destroy()
		return err
	}
	return diff
}

// destroy releases all three sets idempotently.
pub fn (mut d PageBitmapDiff) destroy() {
	d.allocated.destroy()
	d.dirtied.destroy()
	d.freed.destroy()
}

// diff_page_bitmaps classifies newly present, explicitly dirtied retained,
// and newly absent pages. Presence alone never implies a write.
pub fn diff_page_bitmaps(before &PageBitmap, after &PageBitmap) !PageBitmapDiff {
	if !before.present.is_valid() || !after.present.is_valid()
		|| before.present.universe() != after.present.universe() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'page bitmap capacities must match')
	}
	mut diff := PageBitmapDiff{}
	diff.allocated.present = after.present.difference(&before.present)!
	diff.freed.present = before.present.difference(&after.present) or {
		diff.destroy()
		return err
	}
	// Dirty marks are a subset of after.present by construction.
	diff.dirtied.present = if after.dirty.is_valid() {
		before.present.intersection(&after.dirty) or {
			diff.destroy()
			return err
		}
	} else {
		bitset.new_bit_set(before.present.universe()) or {
			diff.destroy()
			return err
		}
	}
	return diff
}
