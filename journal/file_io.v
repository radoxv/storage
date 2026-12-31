module journal

import base.clock
import base.errors
import os
import storage.pages

$if !windows {
	#include <unistd.h>
	#include <fcntl.h>
	#include <sys/file.h>
	#include <sys/stat.h>
	#include <stdio.h>
	#include <errno.h>

	fn C.open(pathname &char, flags i32, mode u32) i32
	fn C.close(fd i32) i32
	fn C.read(fd i32, buf voidptr, count uint) C.ptrdiff_t
	fn C.pread(fd i32, buf voidptr, count uint, offset i64) C.ptrdiff_t
	fn C.pwrite(fd i32, buf voidptr, count uint, offset i64) C.ptrdiff_t
	fn C.fsync(fd i32) i32
	fn C.fdatasync(fd i32) i32
	fn C.ftruncate(fd i32, length u64) i32
	fn C.fstat(fd i32, buf &C.stat) i32
	fn C.flock(fd i32, operation i32) i32
	fn C.rename(old &char, new &char) i32
	fn C.unlink(pathname &char) i32
	fn C.getpid() i32
} $else {
	#flag windows -lbcrypt
	#include <bcrypt.h>

	@[typedef]
	struct C.LARGE_INTEGER {
	mut:
		QuadPart i64
	}

	@[typedef]
	struct C.FILETIME {
	mut:
		dwLowDateTime  u32
		dwHighDateTime u32
	}

	@[typedef]
	struct C.BY_HANDLE_FILE_INFORMATION {
	mut:
		dwFileAttributes     u32
		ftCreationTime       C.FILETIME
		ftLastAccessTime     C.FILETIME
		ftLastWriteTime      C.FILETIME
		dwVolumeSerialNumber u32
		nFileSizeHigh        u32
		nFileSizeLow         u32
		nNumberOfLinks       u32
		nFileIndexHigh       u32
		nFileIndexLow        u32
	}

	fn C.CreateFileW(lpFileName &u16, dwDesiredAccess u32, dwShareMode u32, lpSecurityAttributes voidptr, dwCreationDisposition u32, dwFlagsAndAttributes u32, hTemplateFile voidptr) voidptr
	fn C.ReadFile(hFile voidptr, lpBuffer voidptr, nNumberOfBytesToRead u32, lpNumberOfBytesRead &u32, lpOverlapped voidptr) bool
	fn C.WriteFile(hFile voidptr, lpBuffer voidptr, nNumberOfBytesToWrite u32, lpNumberOfBytesWritten &u32, lpOverlapped voidptr) bool
	fn C.CloseHandle(hObject voidptr) bool
	fn C.GetFileSizeEx(hFile voidptr, lpFileSize &C.LARGE_INTEGER) bool
	fn C.GetFileType(hFile voidptr) u32
	fn C.GetFileInformationByHandle(hFile voidptr, lpFileInformation &C.BY_HANDLE_FILE_INFORMATION) i32
	fn C.GetLastError() u32
	fn C.SetFilePointerEx(hFile voidptr, liDistanceToMove C.LARGE_INTEGER, lpNewFilePointer &C.LARGE_INTEGER, dwMoveMethod u32) bool
	fn C.SetEndOfFile(hFile voidptr) bool
	fn C.MoveFileExW(lpExistingFileName &u16, lpNewFileName &u16, dwFlags u32) bool
	fn C.DeleteFileW(lpFileName &u16) bool

	const win_generic_read = u32(0x80000000)
	const win_generic_write = u32(0x40000000)
	const win_file_share_read = u32(0x00000001)
	const win_file_share_write = u32(0x00000002)
	const win_file_share_delete = u32(0x00000004)
	const win_create_new = u32(1)
	const win_open_existing = u32(3)
	const win_open_always = u32(4)
	const win_file_attribute_directory = u32(0x00000010)
	const win_file_attribute_normal = u32(0x80)
	const win_file_attribute_reparse_point = u32(0x00000400)
	const win_file_flag_open_reparse_point = u32(0x00200000)
	const win_file_flag_backup_semantics = u32(0x02000000)
	const win_file_type_disk = u32(1)
	const win_error_file_not_found = u32(2)
	const win_error_path_not_found = u32(3)
	const win_error_sharing_violation = u32(32)
	const win_error_file_exists = u32(80)
	const win_file_begin = u32(0)
	const win_movefile_replace_existing = u32(0x1)
	const win_movefile_write_through = u32(0x8)
	const win_bcrypt_use_system_preferred_rng = u32(0x00000002)
}

struct JournalLock {
mut:
	fd         i32     = -1
	win_handle voidptr = unsafe { nil }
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

fn c_sidecar_path_copy(path string, suffix string) ![]u8 {
	_ = os.max_path_len
	if path == '' {
		return errors.new_literal(err_invalid_config, .invalid_input, 'path must not be empty')
	}
	for i in 0 .. path.len {
		if path[i] == 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'path contains NUL byte')
		}
	}
	total := path.len + suffix.len + 1
	mut buf := []u8{len: total, cap: total}
	for i in 0 .. path.len {
		buf[i] = path[i]
	}
	for i in 0 .. suffix.len {
		buf[path.len + i] = suffix[i]
	}
	buf[path.len + suffix.len] = 0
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

	fn stat_regular_file_size_nix(fd i32) !u64 {
		mut st := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'stat allocation failed')
		}
		if C.fstat(fd, st) != 0 {
			unsafe { free(voidptr(st)) }
			return errors.new_literal(err_io_failed, .unavailable, 'fstat failed')
		}
		mode := u32(st.st_mode)
		sz := st.st_size
		unsafe { free(voidptr(st)) }
		if (mode & u32(C.S_IFMT)) != u32(C.S_IFREG) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'journal path is not a regular file')
		}
		if sz < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'negative file size')
		}
		return u64(sz)
	}

	fn open_retry_eintr_nix(cpath &char, flags i32, mode u32) i32 {
		for {
			fd := C.open(cpath, flags, mode)
			if fd < 0 && C.errno == C.EINTR {
				continue
			}
			return fd
		}
		return -1
	}

	fn open_or_create_nix(cpath &char, flags i32, mode u32) (i32, bool) {
		mut fd := open_retry_eintr_nix(cpath, flags, 0)
		missing := fd < 0 && C.errno == C.ENOENT
		if missing {
			fd = open_retry_eintr_nix(cpath, flags | C.O_CREAT | C.O_EXCL, mode)
			if fd < 0 && C.errno == C.EEXIST {
				fd = open_retry_eintr_nix(cpath, flags, 0)
			}
		}
		return fd, missing
	}

	fn flock_retry_eintr_nix(fd i32, op i32) i32 {
		for {
			rc := C.flock(fd, op)
			if rc < 0 && C.errno == C.EINTR {
				continue
			}
			return rc
		}
		return -1
	}

	fn acquire_journal_lock_nix(path string) !JournalLock {
		cpath := c_sidecar_path_copy(path, '.lock')!
		defer {
			unsafe { cpath.free() }
		}
		lfd, _ := open_or_create_nix(&char(cpath.data), C.O_RDWR | C.O_CLOEXEC | C.O_NOFOLLOW | C.O_NONBLOCK,
			0o600)
		if lfd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open journal lock file')
		}
		_ = stat_regular_file_size_nix(lfd) or {
			C.close(lfd)
			return err
		}
		if flock_retry_eintr_nix(lfd, C.LOCK_EX | C.LOCK_NB) == -1 {
			flock_err := C.errno
			C.close(lfd)
			if flock_err == C.EWOULDBLOCK || flock_err == C.EAGAIN {
				return errors.new_literal(err_conflict, .conflict, 'journal is already locked by another writer')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'failed to lock journal lock file')
		}
		return JournalLock{
			fd: lfd
		}
	}

	fn release_journal_lock_nix(fd i32) {
		if fd >= 0 {
			_ = C.close(fd)
		}
	}

	fn file_read_all_readonly_nix(path string, max_bytes u64) ![]u8 {
		cpath := c_path_copy(path)!
		defer {
			unsafe { cpath.free() }
		}
		fd := open_retry_eintr_nix(&char(cpath.data), C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW | C.O_NONBLOCK,
			0)
		if fd < 0 {
			if C.errno == C.ENOENT {
				return errors.new_literal(err_io_failed, .not_found, 'journal file not found')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open journal file read-only')
		}
		defer {
			C.close(fd)
		}
		sz := stat_regular_file_size_nix(fd)!
		if sz == 0 {
			return errors.new_literal(err_corrupt_record, .corrupt, 'journal file is empty')
		}
		if sz > max_bytes || sz > u64(max_int) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal file exceeds max_total_bytes')
		}
		mut raw := []u8{len: int(sz), cap: int(sz)}
		mut ok := false
		defer {
			if !ok && raw.cap > 0 {
				unsafe { raw.free() }
			}
		}
		file_pread_exact_nix(fd, mut raw, 0)!
		ok = true
		return raw
	}

	fn file_open_nix(path string, sync_dir bool) !(i32, u64) {
		cpath := c_path_copy(path)!
		defer {
			unsafe { cpath.free() }
		}
		fd, missing := open_or_create_nix(&char(cpath.data), C.O_RDWR | C.O_CLOEXEC | C.O_NOFOLLOW,
			0o644)
		if fd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open journal file')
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
				return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected EOF reading journal')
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
			return errors.new_literal(err_io_failed, .unavailable, 'journal file sync failed')
		}
	}

	fn file_truncate_nix(fd i32, size u64) ! {
		if C.ftruncate(fd, size) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'ftruncate failed')
		}
	}

	fn file_close_nix(fd i32) ! {
		if fd >= 0 {
			if C.close(fd) != 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'close failed')
			}
		}
	}

	fn os_entropy_u64() u64 {
		mut val := u64(0)
		mut got := 0
		urand_path := [u8(`/`), `d`, `e`, `v`, `/`, `u`, `r`, `a`, `n`, `d`, `o`, `m`, 0]!
		fd := C.open(&char(&urand_path[0]), C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW, 0)
		if fd >= 0 {
			for got < 8 {
				n := C.read(fd, unsafe { &u8(&val) + got }, uint(8 - got))
				if n < 0 {
					if C.errno == C.EINTR {
						continue
					}
					break
				}
				if n == 0 {
					break
				}
				got += int(n)
			}
			C.close(fd)
			if got == 8 && val != 0 {
				return val
			}
		}
		mono := clock.monotonic_now().nanos()
		pid := u64(u32(C.getpid()))
		addr := u64(voidptr(unsafe { &val }))
		return mono ^ (pid << 32) ^ addr ^ val
	}

	fn compact_replace_file_nix(mut j Journal, data []u8) ! {
		ctgt := c_path_copy(j.file_path)!
		defer {
			unsafe { ctgt.free() }
		}
		ctmp := c_sidecar_path_copy(j.file_path, '.tmp')!
		defer {
			unsafe { ctmp.free() }
		}
		tmp_flags := C.O_RDWR | C.O_CREAT | C.O_EXCL | C.O_NOFOLLOW | C.O_CLOEXEC
		mut tfd := open_retry_eintr_nix(&char(ctmp.data), tmp_flags, 0o644)
		if tfd < 0 && C.errno == C.EEXIST {
			// unlink removes stale regular files or symlinks without following them.
			_ = C.unlink(&char(ctmp.data))
			tfd = open_retry_eintr_nix(&char(ctmp.data), tmp_flags, 0o644)
		}
		if tfd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to create compaction temp file')
		}
		j.check_compact_write_fault() or {
			C.close(tfd)
			C.unlink(&char(ctmp.data))
			return err
		}
		file_pwrite_exact_nix(tfd, data, 0) or {
			C.close(tfd)
			C.unlink(&char(ctmp.data))
			return err
		}
		if j.cfg.durability == .fsync_data || j.cfg.durability == .fsync_full {
			j.check_sync_fault() or {
				C.close(tfd)
				C.unlink(&char(ctmp.data))
				return err
			}
			file_sync_nix(tfd, j.cfg.durability) or {
				C.close(tfd)
				C.unlink(&char(ctmp.data))
				return err
			}
		}
		if C.close(tfd) != 0 {
			C.unlink(&char(ctmp.data))
			return errors.new_literal(err_io_failed, .unavailable, 'failed to close compaction temp file')
		}
		if C.rename(&char(ctmp.data), &char(ctgt.data)) != 0 {
			C.unlink(&char(ctmp.data))
			return errors.new_literal(err_io_failed, .unavailable, 'atomic rename failed during compaction')
		}
		new_fd, _ := file_open_nix(j.file_path, false) or {
			file_close_nix(j.fd) or { errors.destroy_error(err) }
			j.fd = -1
			j.fenced = true
			return err
		}
		if j.cfg.durability == .fsync_full {
			sync_parent_dir_nix(j.file_path) or {
				file_close_nix(new_fd) or { errors.destroy_error(err) }
				file_close_nix(j.fd) or { errors.destroy_error(err) }
				j.fd = -1
				j.fenced = true
				return err
			}
		}
		old_fd := j.fd
		j.fd = new_fd
		file_close_nix(old_fd) or { errors.destroy_error(err) }
	}
} $else {
	fn check_win_regular_no_reparse(h voidptr) ! {
		if C.GetFileType(h) != win_file_type_disk {
			return errors.new_literal(err_invalid_config, .invalid_input, 'journal path is not a regular file')
		}
		mut info := C.BY_HANDLE_FILE_INFORMATION{}
		if C.GetFileInformationByHandle(h, &info) == 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'GetFileInformationByHandle failed')
		}
		if (info.dwFileAttributes & win_file_attribute_reparse_point) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'journal path must not be a reparse point')
		}
		if (info.dwFileAttributes & win_file_attribute_directory) != 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'journal path is not a regular file')
		}
	}

	fn acquire_journal_lock_win(path string) !JournalLock {
		cpath := c_path_copy(path)!
		unsafe { cpath.free() }
		lock_path := path + '.lock'
		defer {
			unsafe { lock_path.free() }
		}
		wpath := lock_path.to_wide()
		defer {
			unsafe { free(voidptr(wpath)) }
		}
		h := C.CreateFileW(wpath, win_generic_read | win_generic_write, 0, unsafe { nil },
			win_open_always, win_file_attribute_normal | win_file_flag_open_reparse_point,
			unsafe { nil })
		if h == unsafe { nil } || h == voidptr(-1) {
			if C.GetLastError() == win_error_sharing_violation {
				return errors.new_literal(err_conflict, .conflict, 'journal is already locked by another writer')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open journal lock file')
		}
		check_win_regular_no_reparse(h) or {
			C.CloseHandle(h)
			return err
		}
		return JournalLock{
			win_handle: h
		}
	}

	fn release_journal_lock_win(h voidptr) {
		if h != unsafe { nil } && h != voidptr(-1) {
			_ = C.CloseHandle(h)
		}
	}

	fn file_read_all_readonly_win(path string, max_bytes u64) ![]u8 {
		cpath := c_path_copy(path)!
		unsafe { cpath.free() }
		wpath := path.to_wide()
		defer {
			unsafe { free(voidptr(wpath)) }
		}
		h := C.CreateFileW(wpath, win_generic_read, win_file_share_read | win_file_share_write | win_file_share_delete,
			unsafe { nil }, win_open_existing, win_file_attribute_normal | win_file_flag_open_reparse_point | win_file_flag_backup_semantics,
			unsafe { nil })
		if h == unsafe { nil } || h == voidptr(-1) {
			gle := C.GetLastError()
			if gle == win_error_file_not_found || gle == win_error_path_not_found {
				return errors.new_literal(err_io_failed, .not_found, 'journal file not found')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'CreateFileW read-only failed')
		}
		defer {
			C.CloseHandle(h)
		}
		check_win_regular_no_reparse(h)!
		mut li := C.LARGE_INTEGER{}
		if !C.GetFileSizeEx(h, &li) {
			return errors.new_literal(err_io_failed, .unavailable, 'GetFileSizeEx failed')
		}
		if li.QuadPart < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'negative file size')
		}
		sz := u64(li.QuadPart)
		if sz == 0 {
			return errors.new_literal(err_corrupt_record, .corrupt, 'journal file is empty')
		}
		if sz > max_bytes || sz > u64(max_int) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal file exceeds max_total_bytes')
		}
		mut raw := []u8{len: int(sz), cap: int(sz)}
		mut ok := false
		defer {
			if !ok && raw.cap > 0 {
				unsafe { raw.free() }
			}
		}
		file_pread_exact_win(h, mut raw, 0)!
		ok = true
		return raw
	}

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
		pos := C.LARGE_INTEGER{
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
				return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected EOF reading journal')
			}
			done += int(got)
		}
	}

	fn file_pwrite_exact_win(h voidptr, src []u8, offset u64) ! {
		pos := C.LARGE_INTEGER{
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
		_ = os.max_path_len
		if !C.FlushFileBuffers(h) {
			return errors.new_literal(err_io_failed, .unavailable, 'FlushFileBuffers failed')
		}
	}

	fn file_truncate_win(h voidptr, size u64) ! {
		pos := C.LARGE_INTEGER{
			QuadPart: i64(size)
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

	fn os_entropy_u64() u64 {
		mut val := u64(0)
		rc := C.BCryptGenRandom(unsafe { nil }, voidptr(&val), u32(8), win_bcrypt_use_system_preferred_rng)
		if rc == 0 && val != 0 {
			return val
		}
		mono := clock.monotonic_now().nanos()
		pid := u64(os.getpid())
		addr := u64(voidptr(unsafe { &val }))
		return mono ^ (pid << 32) ^ addr ^ val
	}

	fn compact_replace_file_win(mut j Journal, data []u8) ! {
		tmp_path := j.file_path + '.tmp'
		defer {
			unsafe { tmp_path.free() }
		}
		wtmp := tmp_path.to_wide()
		defer {
			unsafe { free(voidptr(wtmp)) }
		}
		wtgt := j.file_path.to_wide()
		defer {
			unsafe { free(voidptr(wtgt)) }
		}
		mut th := C.CreateFileW(wtmp, win_generic_read | win_generic_write, win_file_share_read | win_file_share_write,
			unsafe { nil }, win_create_new, win_file_attribute_normal | win_file_flag_open_reparse_point,
			unsafe { nil })
		if (th == unsafe { nil } || th == voidptr(-1))
			&& C.GetLastError() == win_error_file_exists {
			// DeleteFileW removes stale regular files or symlinks without following them.
			C.DeleteFileW(wtmp)
			th = C.CreateFileW(wtmp, win_generic_read | win_generic_write, win_file_share_read | win_file_share_write,
				unsafe { nil }, win_create_new, win_file_attribute_normal | win_file_flag_open_reparse_point,
				unsafe { nil })
		}
		if th == unsafe { nil } || th == voidptr(-1) {
			return errors.new_literal(err_io_failed, .unavailable, 'CreateFileW temp failed')
		}
		j.check_compact_write_fault() or {
			C.CloseHandle(th)
			C.DeleteFileW(wtmp)
			return err
		}
		file_pwrite_exact_win(th, data, 0) or {
			C.CloseHandle(th)
			C.DeleteFileW(wtmp)
			return err
		}
		use_sync := j.cfg.durability == .fsync_data || j.cfg.durability == .fsync_full
		if use_sync {
			j.check_sync_fault() or {
				C.CloseHandle(th)
				C.DeleteFileW(wtmp)
				return err
			}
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
		file_close_win(j.win_handle)!
		j.win_handle = unsafe { nil }
		move_flags := if use_sync {
			win_movefile_replace_existing | win_movefile_write_through
		} else {
			win_movefile_replace_existing
		}
		if !C.MoveFileExW(wtmp, wtgt, move_flags) {
			C.DeleteFileW(wtmp)
			orig_h, _ := file_open_win(j.file_path) or {
				j.fenced = true
				return err
			}
			j.win_handle = orig_h
			return errors.new_literal(err_io_failed, .unavailable, 'MoveFileExW failed')
		}
		new_h, _ := file_open_win(j.file_path) or {
			j.fenced = true
			return err
		}
		j.win_handle = new_h
	}
}
