module index

import base.errors
import os
import storage.pages

$if !windows {
	#include <unistd.h>
	#include <fcntl.h>
	#include <sys/stat.h>
	#include <sys/file.h>
	#include <stdio.h>
	#include <errno.h>

	fn C.open(pathname &char, flags i32, mode u32) i32
	fn C.close(fd i32) i32
	fn C.read(fd i32, buf voidptr, count uint) C.ptrdiff_t
	fn C.write(fd i32, buf voidptr, count uint) C.ptrdiff_t
	fn C.fsync(fd i32) i32
	fn C.fdatasync(fd i32) i32
	fn C.fstat(fd i32, buf &C.stat) i32
	fn C.stat(pathname &char, buf &C.stat) i32
	fn C.mkdir(pathname &char, mode u32) i32
	fn C.rename(oldpath &char, newpath &char) i32
	fn C.unlink(pathname &char) i32
	fn C.flock(fd i32, operation i32) i32
} $else {
	@[typedef]
	struct C.LARGE_INTEGER {
	mut:
		QuadPart i64
	}

	fn C.CreateFileW(lpFileName &u16, dwDesiredAccess u32, dwShareMode u32, lpSecurityAttributes voidptr, dwCreationDisposition u32, dwFlagsAndAttributes u32, hTemplateFile voidptr) voidptr
	fn C.ReadFile(hFile voidptr, lpBuffer voidptr, nNumberOfBytesToRead u32, lpNumberOfBytesRead &u32, lpOverlapped voidptr) bool
	fn C.WriteFile(hFile voidptr, lpBuffer voidptr, nNumberOfBytesToWrite u32, lpNumberOfBytesWritten &u32, lpOverlapped voidptr) bool
	fn C.CloseHandle(hObject voidptr) bool
	fn C.GetFileSizeEx(hFile voidptr, lpFileSize &C.LARGE_INTEGER) bool
	fn C.CreateDirectoryW(lpPathName &u16, lpSecurityAttributes voidptr) bool
	fn C.MoveFileExW(lpExistingFileName &u16, lpNewFileName &u16, dwFlags u32) bool
	fn C.DeleteFileW(lpFileName &u16) bool
	fn C.GetFileAttributesW(lpFileName &u16) u32
	fn C.GetLastError() u32

	const win_generic_read = u32(0x80000000)
	const win_generic_write = u32(0x40000000)
	const win_file_share_read = u32(0x00000001)
	const win_file_share_write = u32(0x00000002)
	const win_create_new = u32(1)
	const win_create_always = u32(2)
	const win_open_existing = u32(3)
	const win_open_always = u32(4)
	const win_file_attribute_normal = u32(0x80)
	const win_invalid_file_attributes = u32(0xffffffff)
	const win_movefile_replace_existing = u32(0x1)
	const win_movefile_write_through = u32(0x8)
	const win_error_already_exists = u32(183)
	const win_error_file_not_found = u32(2)
	const win_error_path_not_found = u32(3)
}

struct AtomicReplaceState {
mut:
	post_rename bool
}

struct DirLock {
mut:
	fd     i32     = -1
	handle voidptr = unsafe { nil }
}

fn (mut lk DirLock) release() {
	$if !windows {
		if lk.fd >= 0 {
			C.flock(lk.fd, C.LOCK_UN)
			C.close(lk.fd)
			lk.fd = -1
		}
	} $else {
		if lk.handle != unsafe { nil } {
			C.CloseHandle(lk.handle)
			lk.handle = unsafe { nil }
		}
	}
}

fn c_path_buf(path string) ![]u8 {
	if path == '' {
		return errors.new_literal(err_invalid_config, .invalid_input, 'path must not be empty')
	}
	for i in 0 .. path.len {
		if path[i] == 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'path contains NUL byte')
		}
	}
	mut buf := []u8{len: path.len + 1, cap: path.len + 1}
	for i in 0 .. path.len {
		buf[i] = path[i]
	}
	buf[path.len] = 0
	return buf
}

fn join_path_owned(dir string, name string) string {
	if dir == '' {
		return name.clone()
	}
	last := dir[dir.len - 1]
	if last == `/` || last == `\\` {
		mut buf := []u8{len: dir.len + name.len, cap: dir.len + name.len}
		for i in 0 .. dir.len {
			buf[i] = dir[i]
		}
		for i in 0 .. name.len {
			buf[dir.len + i] = name[i]
		}
		res := unsafe { buf.bytestr() }
		unsafe { buf.free() }
		return res
	}
	mut buf := []u8{len: dir.len + 1 + name.len, cap: dir.len + 1 + name.len}
	for i in 0 .. dir.len {
		buf[i] = dir[i]
	}
	buf[dir.len] = `/`
	for i in 0 .. name.len {
		buf[dir.len + 1 + i] = name[i]
	}
	res := unsafe { buf.bytestr() }
	unsafe { buf.free() }
	return res
}

fn append_suffix_owned(path string, suffix string) string {
	mut buf := []u8{len: path.len + suffix.len, cap: path.len + suffix.len}
	for i in 0 .. path.len {
		buf[i] = path[i]
	}
	for i in 0 .. suffix.len {
		buf[path.len + i] = suffix[i]
	}
	res := unsafe { buf.bytestr() }
	unsafe { buf.free() }
	return res
}

$if !windows {
	fn sync_parent_dir_nix(path string) ! {
		mut idx := -1
		for i := path.len - 1; i >= 0; i-- {
			if path[i] == `/` {
				idx = i
				break
			}
		}
		mut cdir := []u8{}
		if idx < 0 {
			cdir = [u8(`.`), 0]
		} else if idx == 0 {
			cdir = [u8(`/`), 0]
		} else {
			cdir = []u8{len: idx + 1, cap: idx + 1}
			for i in 0 .. idx {
				cdir[i] = path[i]
			}
			cdir[idx] = 0
		}
		defer {
			unsafe { cdir.free() }
		}
		// vlint:allow(ffi-open-missing-nofollow): Directory fd is used only for fsync after file open/rename already resolved the parent path; symlinked data dirs must work.
		dfd := C.open(&char(cdir.data), C.O_RDONLY | C.O_CLOEXEC | C.O_DIRECTORY, 0)
		if dfd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open parent directory for fsync')
		}
		rc := C.fsync(dfd)
		C.close(dfd)
		if rc != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'parent directory fsync failed')
		}
	}

	fn file_exists_nix(path string) !bool {
		cpath := c_path_buf(path)!
		defer {
			unsafe { cpath.free() }
		}
		mut st := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'stat allocation failed')
		}
		rc := C.stat(&char(cpath.data), st)
		unsafe { free(voidptr(st)) }
		if rc == 0 {
			return true
		}
		if C.errno == C.ENOENT {
			return false
		}
		return errors.new_literal(err_io_failed, .unavailable, 'stat failed')
	}

	fn ensure_dir_nix(path string) ! {
		cpath := c_path_buf(path)!
		defer {
			unsafe { cpath.free() }
		}
		if C.mkdir(&char(cpath.data), 0o755) == 0 {
			return
		}
		if C.errno == C.EEXIST {
			return
		}
		// Recursively ensure parent if ENOENT
		mut idx := -1
		for i := path.len - 1; i >= 0; i-- {
			if path[i] == `/` {
				idx = i
				break
			}
		}
		if idx > 0 {
			parent := path[..idx]
			defer {
				unsafe { parent.free() }
			}
			ensure_dir_nix(parent)!
			if C.mkdir(&char(cpath.data), 0o755) == 0 || C.errno == C.EEXIST {
				return
			}
		}
		return errors.new_literal(err_io_failed, .unavailable, 'mkdir failed')
	}

	fn read_entire_file_nix(path string) ![]u8 {
		cpath := c_path_buf(path)!
		defer {
			unsafe { cpath.free() }
		}
		fd := C.open(&char(cpath.data), C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW, 0)
		if fd < 0 {
			if C.errno == C.ENOENT {
				return errors.new_literal(err_not_found, .not_found, 'file not found')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open file for read')
		}
		mut st := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st == unsafe { nil } {
			C.close(fd)
			return errors.new_literal(err_io_failed, .unavailable, 'stat allocation failed')
		}
		if C.fstat(fd, st) != 0 {
			unsafe { free(voidptr(st)) }
			C.close(fd)
			return errors.new_literal(err_io_failed, .unavailable, 'fstat failed')
		}
		sz := st.st_size
		unsafe { free(voidptr(st)) }
		if sz < 0 || sz > i64(1 << 30) {
			C.close(fd)
			return errors.new_literal(err_io_failed, .unavailable, 'invalid file size')
		}
		total := int(sz)
		mut out := []u8{len: total, cap: total}
		mut done := 0
		for done < total {
			n := C.read(fd, unsafe { &u8(out.data) + done }, uint(total - done))
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				unsafe { out.free() }
				C.close(fd)
				return errors.new_literal(err_io_failed, .unavailable, 'read failed')
			}
			if n == 0 {
				unsafe { out.free() }
				C.close(fd)
				return errors.new_literal(err_io_failed, .unavailable, 'unexpected eof on read')
			}
			done += int(n)
		}
		C.close(fd)
		return out
	}

	fn write_file_sync_nix(path string, data []u8, dur pages.DurabilityMode, create_new bool) ! {
		cpath := c_path_buf(path)!
		defer {
			unsafe { cpath.free() }
		}
		flags := C.O_WRONLY | C.O_CLOEXEC | C.O_NOFOLLOW
		mut fd := i32(-1)
		if !create_new {
			fd = C.open(&char(cpath.data), flags | C.O_TRUNC, 0)
		}
		if create_new || (fd < 0 && C.errno == C.ENOENT) {
			fd = C.open(&char(cpath.data), flags | C.O_CREAT | C.O_EXCL, 0o644)
			if !create_new && fd < 0 && C.errno == C.EEXIST {
				fd = C.open(&char(cpath.data), flags | C.O_TRUNC, 0)
			}
		}
		if fd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open file for write')
		}
		mut done := 0
		for done < data.len {
			n := C.write(fd, unsafe { &u8(data.data) + done }, uint(data.len - done))
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				C.close(fd)
				if create_new {
					C.unlink(&char(cpath.data))
				}
				return errors.new_literal(err_io_failed, .unavailable, 'write failed')
			}
			if n == 0 {
				C.close(fd)
				if create_new {
					C.unlink(&char(cpath.data))
				}
				return errors.new_literal(err_io_failed, .unavailable, 'short write')
			}
			done += int(n)
		}
		if dur == .fsync_data {
			if C.fdatasync(fd) != 0 {
				C.close(fd)
				if create_new {
					C.unlink(&char(cpath.data))
				}
				return errors.new_literal(err_io_failed, .unavailable, 'fdatasync failed')
			}
		} else if dur == .fsync_full {
			if C.fsync(fd) != 0 {
				C.close(fd)
				if create_new {
					C.unlink(&char(cpath.data))
				}
				return errors.new_literal(err_io_failed, .unavailable, 'fsync failed')
			}
		}
		if C.close(fd) != 0 {
			if create_new {
				C.unlink(&char(cpath.data))
			}
			return errors.new_literal(err_io_failed, .unavailable, 'close failed')
		}
	}

	fn atomic_replace_file_nix(tmp_path string, dst_path string, dur pages.DurabilityMode, mut st AtomicReplaceState) ! {
		st.post_rename = false
		ctmp := c_path_buf(tmp_path)!
		defer {
			unsafe { ctmp.free() }
		}
		cdst := c_path_buf(dst_path)!
		defer {
			unsafe { cdst.free() }
		}
		if C.rename(&char(ctmp.data), &char(cdst.data)) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'atomic rename failed')
		}
		st.post_rename = true
		if dur == .fsync_full {
			sync_parent_dir_nix(dst_path)!
		}
	}

	fn remove_file_nix(path string) {
		cpath := c_path_buf(path) or {
			errors.destroy_error(err)
			return
		}
		defer {
			unsafe { cpath.free() }
		}
		C.unlink(&char(cpath.data))
	}
} $else {
	fn to_wide_owned(s string) []u16 {
		w := s.to_wide()
		mut len := 0
		unsafe {
			for w[len] != 0 {
				len++
			}
		}
		mut out := []u16{len: len + 1, cap: len + 1}
		for i in 0 .. len {
			out[i] = unsafe { w[i] }
		}
		out[len] = 0
		unsafe { free(voidptr(w)) }
		return out
	}
}

fn idx_file_exists(path string) !bool {
	_ = os.max_path_len
	$if !windows {
		return file_exists_nix(path)
	} $else {
		w := to_wide_owned(path)
		defer {
			unsafe { w.free() }
		}
		attrs := C.GetFileAttributesW(&u16(w.data))
		if attrs != win_invalid_file_attributes {
			return true
		}
		le := C.GetLastError()
		if le == win_error_file_not_found || le == win_error_path_not_found {
			return false
		}
		return errors.new_literal(err_io_failed, .unavailable, 'GetFileAttributesW failed')
	}
}

fn idx_ensure_dir(path string) ! {
	$if !windows {
		ensure_dir_nix(path)!
	} $else {
		w := to_wide_owned(path)
		defer {
			unsafe { w.free() }
		}
		if C.CreateDirectoryW(&u16(w.data), unsafe { nil }) {
			return
		}
		if C.GetLastError() == win_error_already_exists {
			return
		}
		// Recursively create intermediate parent directories on '/' or '\'.
		mut prefix := []u16{len: w.len, cap: w.len}
		defer {
			unsafe { prefix.free() }
		}
		for i in 1 .. w.len - 1 {
			ch := w[i]
			if ch == u16(`/`) || ch == u16(`\\`) {
				for j in 0 .. i {
					prefix[j] = w[j]
				}
				prefix[i] = 0
				_ = C.CreateDirectoryW(&u16(prefix.data), unsafe { nil })
			}
		}
		if C.CreateDirectoryW(&u16(w.data), unsafe { nil })
			|| C.GetLastError() == win_error_already_exists {
			return
		}
		return errors.new_literal(err_io_failed, .unavailable, 'CreateDirectoryW failed')
	}
}

fn idx_read_entire_file(path string) ![]u8 {
	$if !windows {
		return read_entire_file_nix(path)
	} $else {
		w := to_wide_owned(path)
		defer {
			unsafe { w.free() }
		}
		h := C.CreateFileW(&u16(w.data), win_generic_read, win_file_share_read | win_file_share_write,
			unsafe { nil }, win_open_existing, win_file_attribute_normal, unsafe { nil })
		if h == voidptr(-1) {
			le := C.GetLastError()
			if le == win_error_file_not_found || le == win_error_path_not_found {
				return errors.new_literal(err_not_found, .not_found, 'file not found')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'CreateFileW read failed')
		}
		mut li := C.LARGE_INTEGER{}
		if !C.GetFileSizeEx(h, &li) {
			C.CloseHandle(h)
			return errors.new_literal(err_io_failed, .unavailable, 'GetFileSizeEx failed')
		}
		if li.QuadPart < 0 || li.QuadPart > i64(1 << 30) {
			C.CloseHandle(h)
			return errors.new_literal(err_io_failed, .unavailable, 'invalid file size')
		}
		total := int(li.QuadPart)
		mut out := []u8{len: total, cap: total}
		mut done := 0
		for done < total {
			mut got := u32(0)
			if !C.ReadFile(h, unsafe { &u8(out.data) + done }, u32(total - done), &got,
				unsafe { nil }) || got == 0 {
				unsafe { out.free() }
				C.CloseHandle(h)
				return errors.new_literal(err_io_failed, .unavailable, 'ReadFile failed')
			}
			done += int(got)
		}
		C.CloseHandle(h)
		return out
	}
}

fn idx_write_file_sync_mode(path string, data []u8, dur pages.DurabilityMode, create_new bool) ! {
	$if !windows {
		write_file_sync_nix(path, data, dur, create_new)!
	} $else {
		w := to_wide_owned(path)
		defer {
			unsafe { w.free() }
		}
		disp := if create_new { win_create_new } else { win_create_always }
		h := C.CreateFileW(&u16(w.data), win_generic_write, win_file_share_read | win_file_share_write,
			unsafe { nil }, disp, win_file_attribute_normal, unsafe { nil })
		if h == voidptr(-1) {
			return errors.new_literal(err_io_failed, .unavailable, 'CreateFileW write failed')
		}
		mut done := 0
		for done < data.len {
			mut wrote := u32(0)
			if !C.WriteFile(h, unsafe { &u8(data.data) + done }, u32(data.len - done),
				&wrote, unsafe { nil }) || wrote == 0 {
				C.CloseHandle(h)
				if create_new {
					C.DeleteFileW(&u16(w.data))
				}
				return errors.new_literal(err_io_failed, .unavailable, 'WriteFile failed')
			}
			done += int(wrote)
		}
		if dur == .fsync_data || dur == .fsync_full {
			if !C.FlushFileBuffers(h) {
				C.CloseHandle(h)
				if create_new {
					C.DeleteFileW(&u16(w.data))
				}
				return errors.new_literal(err_io_failed, .unavailable, 'FlushFileBuffers failed')
			}
		}
		if !C.CloseHandle(h) {
			if create_new {
				C.DeleteFileW(&u16(w.data))
			}
			return errors.new_literal(err_io_failed, .unavailable, 'CloseHandle failed')
		}
	}
}

fn parse_sst_filename_id(name string) (u64, bool) {
	// Matches exact "sst_<digits>.lsst" (minimum 10 bytes: "sst_0.lsst").
	if name.len < 10 {
		return u64(0), false
	}
	if name[0] != `s` || name[1] != `s` || name[2] != `t` || name[3] != `_` {
		return u64(0), false
	}
	end := name.len - 5
	if name[end] != `.` || name[end + 1] != `l` || name[end + 2] != `s`
		|| name[end + 3] != `s` || name[end + 4] != `t` {
		return u64(0), false
	}
	mut val := u64(0)
	for i := 4; i < end; i++ {
		c := name[i]
		if c < `0` || c > `9` {
			return u64(0), false
		}
		digit := u64(c - `0`)
		if val > (max_u64 - digit) / 10 {
			return u64(0), false
		}
		val = val * 10 + digit
	}
	return val, true
}

fn idx_sweep_orphan_ssts(dir_path string, live_table_ids []u64) {
	entries := os.ls(dir_path) or {
		errors.destroy_error(err)
		return
	}
	defer {
		unsafe { entries.free() }
	}
	for i in 0 .. entries.len {
		name := entries[i]
		if name == 'MANIFEST.tmp' {
			p := join_path_owned(dir_path, name)
			idx_remove_file(p)
			unsafe { p.free() }
			continue
		}
		tid, is_sst := parse_sst_filename_id(name)
		if is_sst && !contains_u64(live_table_ids, tid) {
			p := join_path_owned(dir_path, name)
			idx_remove_file(p)
			unsafe { p.free() }
		}
	}
}

fn idx_write_file_sync(path string, data []u8, dur pages.DurabilityMode) ! {
	idx_write_file_sync_mode(path, data, dur, false)!
}

fn idx_write_new_file_sync(path string, data []u8, dur pages.DurabilityMode) ! {
	idx_write_file_sync_mode(path, data, dur, true)!
}

fn idx_atomic_replace_file(tmp_path string, dst_path string, dur pages.DurabilityMode, mut st AtomicReplaceState) ! {
	$if !windows {
		atomic_replace_file_nix(tmp_path, dst_path, dur, mut st)!
	} $else {
		st.post_rename = false
		wtmp := to_wide_owned(tmp_path)
		defer {
			unsafe { wtmp.free() }
		}
		wdst := to_wide_owned(dst_path)
		defer {
			unsafe { wdst.free() }
		}
		mut flags := win_movefile_replace_existing
		if dur == .fsync_data || dur == .fsync_full {
			flags |= win_movefile_write_through
		}
		if !C.MoveFileExW(&u16(wtmp.data), &u16(wdst.data), flags) {
			return errors.new_literal(err_io_failed, .unavailable, 'MoveFileExW failed')
		}
		st.post_rename = true
	}
}

fn idx_acquire_dir_lock(lock_path string) !DirLock {
	$if !windows {
		cpath := c_path_buf(lock_path)!
		defer {
			unsafe { cpath.free() }
		}
		flags := C.O_RDWR | C.O_CLOEXEC | C.O_NOFOLLOW
		mut fd := C.open(&char(cpath.data), flags, 0)
		if fd < 0 && C.errno == C.ENOENT {
			fd = C.open(&char(cpath.data), flags | C.O_CREAT | C.O_EXCL, 0o644)
			if fd < 0 && C.errno == C.EEXIST {
				fd = C.open(&char(cpath.data), flags, 0)
			}
		}
		if fd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open lsm lock file')
		}
		if C.flock(fd, C.LOCK_EX | C.LOCK_NB) != 0 {
			C.close(fd)
			return errors.new_literal(err_io_failed, .conflict, 'lsm directory is already locked')
		}
		return DirLock{
			fd: fd
		}
	} $else {
		w := to_wide_owned(lock_path)
		defer {
			unsafe { w.free() }
		}
		h := C.CreateFileW(&u16(w.data), win_generic_read | win_generic_write, 0, unsafe { nil },
			win_open_always, win_file_attribute_normal, unsafe { nil })
		if h == voidptr(-1) {
			return errors.new_literal(err_io_failed, .conflict, 'lsm directory is already locked')
		}
		return DirLock{
			handle: h
		}
	}
}

fn idx_remove_file(path string) {
	$if !windows {
		remove_file_nix(path)
	} $else {
		w := to_wide_owned(path)
		defer {
			unsafe { w.free() }
		}
		C.DeleteFileW(&u16(w.data))
	}
}
