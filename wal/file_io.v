module wal

import base.errors
import os
import storage.pages

$if !windows {
	#include <unistd.h>
	#include <fcntl.h>
	#include <sys/stat.h>
	#include <errno.h>
	#include <stdio.h>
	#include <time.h>

	fn C.open(pathname &char, flags i32, mode u32) i32
	fn C.close(fd i32) i32
	fn C.read(fd i32, buf voidptr, count uint) C.ptrdiff_t
	fn C.pread(fd i32, buf voidptr, count uint, offset i64) C.ptrdiff_t
	fn C.pwrite(fd i32, buf voidptr, count uint, offset i64) C.ptrdiff_t
	fn C.fsync(fd i32) i32
	fn C.fdatasync(fd i32) i32
	fn C.fstat(fd i32, buf &C.stat) i32
	fn C.ftruncate(fd i32, length u64) i32
	fn C.rename(oldpath &char, newpath &char) i32
	fn C.unlink(pathname &char) i32
	fn C.time(t voidptr) i64
} $else {
	#include <time.h>

	fn C.time(t voidptr) i64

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
	fn C.SetFilePointerEx(hFile voidptr, liDistanceToMove C.LARGE_INTEGER, lpNewFilePointer &C.LARGE_INTEGER, dwMoveMethod u32) bool
	fn C.SetEndOfFile(hFile voidptr) bool
	fn C.MoveFileExW(lpExistingFileName &u16, lpNewFileName &u16, dwFlags u32) bool
	fn C.DeleteFileW(lpFileName &u16) bool

	const win_generic_read = u32(0x80000000)
	const win_generic_write = u32(0x40000000)
	const win_file_share_read = u32(0x00000001)
	const win_file_share_write = u32(0x00000002)
	const win_open_always = u32(4)
	const win_create_always = u32(2)
	const win_file_attribute_normal = u32(0x80)
	const win_file_begin = u32(0)
	const win_movefile_replace_existing = u32(0x1)
	const win_movefile_write_through = u32(0x8)
}

fn c_path_copy(path string) ![]u8 {
	_ = os.max_path_len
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

	fn stat_file_size_nix(fd i32) !u64 {
		mut st := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'stat allocation failed')
		}
		if C.fstat(fd, st) != 0 {
			unsafe { free(voidptr(st)) }
			return errors.new_literal(err_io_failed, .unavailable, 'fstat failed')
		}
		sz := st.st_size
		unsafe { free(voidptr(st)) }
		if sz < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'negative file size')
		}
		return u64(sz)
	}

	fn file_open_nix(path string, sync_dir bool) !(i32, u64) {
		cpath := c_path_copy(path)!
		defer {
			unsafe { cpath.free() }
		}
		flags := C.O_RDWR | C.O_CLOEXEC | C.O_NOFOLLOW
		mut fd := C.open(&char(cpath.data), flags, 0)
		missing := fd < 0 && C.errno == C.ENOENT
		if missing {
			fd = C.open(&char(cpath.data), flags | C.O_CREAT | C.O_EXCL, 0o644)
			if fd < 0 && C.errno == C.EEXIST {
				fd = C.open(&char(cpath.data), flags, 0)
			}
		}
		if fd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open wal file')
		}
		sz := stat_file_size_nix(fd) or {
			C.close(fd)
			return err
		}
		if missing && sync_dir {
			sync_parent_dir_nix(path) or {
				C.close(fd)
				return err
			}
		}
		return fd, sz
	}

	fn file_pread_exact_nix(fd i32, mut dst []u8, offset u64) ! {
		mut done := 0
		for done < dst.len {
			n := C.pread(fd, unsafe { &u8(dst.data) + done }, uint(dst.len - done),
				i64(offset + u64(done)))
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				return errors.new_literal(err_io_failed, .unavailable, 'pread failed')
			}
			if n == 0 {
				return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected EOF reading wal')
			}
			done += int(n)
		}
	}

	fn file_pwrite_exact_nix(fd i32, src []u8, offset u64) ! {
		mut done := 0
		for done < src.len {
			n := C.pwrite(fd, unsafe { &u8(src.data) + done }, uint(src.len - done),
				i64(offset + u64(done)))
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				return errors.new_literal(err_io_failed, .unavailable, 'pwrite failed')
			}
			if n == 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'pwrite wrote 0 bytes')
			}
			done += int(n)
		}
	}

	fn file_sync_nix(fd i32, mode pages.DurabilityMode) ! {
		rc := if mode == .fsync_data { C.fdatasync(fd) } else { C.fsync(fd) }
		if rc != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'wal file sync failed')
		}
	}

	fn file_truncate_nix(fd i32, length u64) ! {
		if C.ftruncate(fd, length) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'wal ftruncate failed')
		}
	}

	fn file_close_nix(fd i32) ! {
		if fd >= 0 {
			if C.close(fd) != 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'close failed')
			}
		}
	}

	struct WalAtomicReplaceState {
	mut:
		post_rename bool
	}

	fn file_atomic_replace_nix(path string, data []u8, mode pages.DurabilityMode, mut st WalAtomicReplaceState) ! {
		st.post_rename = false
		tmp_path := '${path}.tmp'
		defer {
			unsafe { tmp_path.free() }
		}
		ctmp := c_path_copy(tmp_path)!
		defer {
			unsafe { ctmp.free() }
		}
		cpath := c_path_copy(path)!
		defer {
			unsafe { cpath.free() }
		}
		tmp_flags := C.O_RDWR | C.O_CREAT | C.O_EXCL | C.O_CLOEXEC | C.O_NOFOLLOW
		mut tfd := C.open(&char(ctmp.data), tmp_flags, 0o644)
		if tfd < 0 && C.errno == C.EEXIST {
			// Remove a stale checkpoint temp entry without opening its target.
			C.unlink(&char(ctmp.data))
			tfd = C.open(&char(ctmp.data), tmp_flags, 0o644)
		}
		if tfd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open wal checkpoint temp file')
		}
		file_pwrite_exact_nix(tfd, data, 0) or {
			C.close(tfd)
			C.unlink(&char(ctmp.data))
			return err
		}
		if mode == .fsync_data || mode == .fsync_full {
			file_sync_nix(tfd, mode) or {
				C.close(tfd)
				C.unlink(&char(ctmp.data))
				return err
			}
		}
		if C.close(tfd) != 0 {
			C.unlink(&char(ctmp.data))
			return errors.new_literal(err_io_failed, .unavailable, 'failed to close wal checkpoint temp file')
		}
		if C.rename(&char(ctmp.data), &char(cpath.data)) != 0 {
			C.unlink(&char(ctmp.data))
			return errors.new_literal(err_io_failed, .unavailable, 'failed to rename wal checkpoint file')
		}
		st.post_rename = true
		if mode == .fsync_full {
			sync_parent_dir_nix(path)!
		}
	}

	fn os_random_u64_nix() ?u64 {
		fd := C.open(c'/dev/urandom', C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW, 0)
		if fd < 0 {
			return none
		}
		mut buf := [8]u8{}
		mut done := 0
		for done < 8 {
			n := C.read(fd, unsafe { &buf[done] }, uint(8 - done))
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				C.close(fd)
				return none
			}
			if n == 0 {
				C.close(fd)
				return none
			}
			done += int(n)
		}
		C.close(fd)
		mut v := u64(0)
		for i in 0 .. 8 {
			v |= u64(buf[i]) << (u64(i) * 8)
		}
		if v == 0 {
			return none
		}
		return v
	}
} $else {
	fn file_open_win(path string) !(voidptr, u64) {
		cpath := c_path_copy(path)!
		unsafe { cpath.free() }
		wpath := path.to_wide()
		defer {
			unsafe { free(voidptr(wpath)) }
		}
		h := C.CreateFileW(wpath, win_generic_read | win_generic_write, win_file_share_read | win_file_share_write,
			unsafe { nil }, win_open_always, win_file_attribute_normal, unsafe { nil })
		if h == unsafe { nil } || h == voidptr(-1) {
			return errors.new_literal(err_io_failed, .unavailable, 'CreateFileW failed')
		}
		mut li := C.LARGE_INTEGER{}
		if !C.GetFileSizeEx(h, &li) {
			C.CloseHandle(h)
			return errors.new_literal(err_io_failed, .unavailable, 'GetFileSizeEx failed')
		}
		if li.QuadPart < 0 {
			C.CloseHandle(h)
			return errors.new_literal(err_io_failed, .unavailable, 'negative file size')
		}
		return h, u64(li.QuadPart)
	}

	fn file_pread_exact_win(h voidptr, mut dst []u8, offset u64) ! {
		mut pos := C.LARGE_INTEGER{
			QuadPart: i64(offset)
		}
		if !C.SetFilePointerEx(h, pos, unsafe { nil }, win_file_begin) {
			return errors.new_literal(err_io_failed, .unavailable, 'SetFilePointerEx failed')
		}
		mut done := 0
		for done < dst.len {
			mut got := u32(0)
			if !C.ReadFile(h, unsafe { &u8(dst.data) + done }, u32(dst.len - done),
				&got, unsafe { nil }) {
				return errors.new_literal(err_io_failed, .unavailable, 'ReadFile failed')
			}
			if got == 0 {
				return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected EOF reading wal')
			}
			done += int(got)
		}
	}

	fn file_pwrite_exact_win(h voidptr, src []u8, offset u64) ! {
		mut pos := C.LARGE_INTEGER{
			QuadPart: i64(offset)
		}
		if !C.SetFilePointerEx(h, pos, unsafe { nil }, win_file_begin) {
			return errors.new_literal(err_io_failed, .unavailable, 'SetFilePointerEx failed')
		}
		mut done := 0
		for done < src.len {
			mut wrote := u32(0)
			if !C.WriteFile(h, unsafe { &u8(src.data) + done }, u32(src.len - done),
				&wrote, unsafe { nil }) {
				return errors.new_literal(err_io_failed, .unavailable, 'WriteFile failed')
			}
			if wrote == 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'WriteFile wrote 0 bytes')
			}
			done += int(wrote)
		}
	}

	fn file_sync_win(h voidptr) ! {
		if !C.FlushFileBuffers(h) {
			return errors.new_literal(err_io_failed, .unavailable, 'FlushFileBuffers failed')
		}
	}

	fn file_truncate_win(h voidptr, length u64) ! {
		mut pos := C.LARGE_INTEGER{
			QuadPart: i64(length)
		}
		if !C.SetFilePointerEx(h, pos, unsafe { nil }, win_file_begin) {
			return errors.new_literal(err_io_failed, .unavailable, 'SetFilePointerEx failed')
		}
		if !C.SetEndOfFile(h) {
			return errors.new_literal(err_io_failed, .unavailable, 'SetEndOfFile failed')
		}
	}

	fn file_close_win(h voidptr) ! {
		if h != unsafe { nil } && h != voidptr(-1) {
			if !C.CloseHandle(h) {
				return errors.new_literal(err_io_failed, .unavailable, 'CloseHandle failed')
			}
		}
	}

	fn file_write_temp_win(path string, data []u8, mode pages.DurabilityMode) ! {
		tmp_path := '${path}.tmp'
		defer {
			unsafe { tmp_path.free() }
		}
		wtmp := tmp_path.to_wide()
		defer {
			unsafe { free(voidptr(wtmp)) }
		}
		th := C.CreateFileW(wtmp, win_generic_read | win_generic_write, 0, unsafe { nil },
			win_create_always, win_file_attribute_normal, unsafe { nil })
		if th == unsafe { nil } || th == voidptr(-1) {
			return errors.new_literal(err_io_failed, .unavailable, 'CreateFileW temp failed')
		}
		file_pwrite_exact_win(th, data, 0) or {
			C.CloseHandle(th)
			C.DeleteFileW(wtmp)
			return err
		}
		if mode == .fsync_data || mode == .fsync_full {
			file_sync_win(th) or {
				C.CloseHandle(th)
				C.DeleteFileW(wtmp)
				return err
			}
		}
		if !C.CloseHandle(th) {
			C.DeleteFileW(wtmp)
			return errors.new_literal(err_io_failed, .unavailable, 'CloseHandle temp failed')
		}
	}

	fn file_move_replace_win(path string, mode pages.DurabilityMode) ! {
		tmp_path := '${path}.tmp'
		defer {
			unsafe { tmp_path.free() }
		}
		wtmp := tmp_path.to_wide()
		defer {
			unsafe { free(voidptr(wtmp)) }
		}
		wpath := path.to_wide()
		defer {
			unsafe { free(voidptr(wpath)) }
		}
		flags := if mode == .fsync_data || mode == .fsync_full {
			win_movefile_replace_existing | win_movefile_write_through
		} else {
			win_movefile_replace_existing
		}
		if !C.MoveFileExW(wtmp, wpath, flags) {
			C.DeleteFileW(wtmp)
			return errors.new_literal(err_io_failed, .unavailable, 'MoveFileExW failed')
		}
	}
}
