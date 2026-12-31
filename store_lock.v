module storage

import base.errors
import os

$if !windows {
	#include <unistd.h>
	#include <fcntl.h>
	#include <sys/file.h>
	#include <sys/stat.h>
	#include <errno.h>
	#include <time.h>

	fn C.open(pathname &char, flags i32, mode u32) i32
	fn C.read(fd i32, buf voidptr, count uint) C.ptrdiff_t
	fn C.close(fd i32) i32
	fn C.flock(fd i32, operation i32) i32
	fn C.unlink(pathname &char) i32
	fn C.mkdir(pathname &char, mode u32) i32
	fn C.rmdir(pathname &char) i32
	fn C.stat(pathname &char, buf &C.stat) i32
	fn C.time(t voidptr) i64
} $else {
	#include <time.h>

	fn C.CreateFileW(lpFileName &u16, dwDesiredAccess u32, dwShareMode u32, lpSecurityAttributes voidptr, dwCreationDisposition u32, dwFlagsAndAttributes u32, hTemplateFile voidptr) voidptr
	fn C.CloseHandle(hObject voidptr) bool
	fn C.DeleteFileW(lpFileName &u16) bool
	fn C.GetLastError() u32
	fn C.time(t voidptr) i64

	const win_generic_read = u32(0x80000000)
	const win_generic_write = u32(0x40000000)
	const win_open_always = u32(4)
	const win_file_attribute_normal = u32(0x80)
}

fn c_path_bytes(path string) ![]u8 {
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

fn join_store_path(dir_path string, name string) string {
	if dir_path == '' {
		return name.clone()
	}
	last := dir_path[dir_path.len - 1]
	need_sep := last != `/` && last != `\\`
	total := dir_path.len + (if need_sep { 1 } else { 0 }) + name.len
	mut buf := unsafe { malloc_noscan(total + 1) }
	if buf == unsafe { nil } {
		return ''
	}
	unsafe {
		for i in 0 .. dir_path.len {
			buf[i] = dir_path[i]
		}
		mut pos := dir_path.len
		if need_sep {
			buf[pos] = `/`
			pos++
		}
		for i in 0 .. name.len {
			buf[pos + i] = name[i]
		}
		buf[total] = 0
		return tos(buf, total)
	}
}

fn ensure_store_dir(dir_path string) ! {
	if dir_path == '' {
		return errors.new_literal(err_invalid_config, .invalid_input, 'dir_path must not be empty')
	}
	$if !windows {
		cpath := c_path_bytes(dir_path)!
		defer {
			unsafe { cpath.free() }
		}
		mut st_buf := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st_buf == unsafe { nil } {
			return errors.new_literal(err_io_failed, .unavailable, 'stat allocation failed')
		}
		defer {
			unsafe { free(voidptr(st_buf)) }
		}
		if C.stat(&char(cpath.data), st_buf) == 0 {
			if (u32(st_buf.st_mode) & u32(0o170000)) != u32(0o040000) {
				return errors.new_literal(err_invalid_config, .invalid_input, 'store path exists and is not a directory')
			}
			return
		}
		// Create intermediate directories if needed.
		for i in 1 .. dir_path.len {
			if dir_path[i] == `/` {
				mut sub := []u8{len: i + 1, cap: i + 1}
				for j in 0 .. i {
					sub[j] = dir_path[j]
				}
				sub[i] = 0
				_ = C.mkdir(&char(sub.data), 0o755)
				unsafe { sub.free() }
			}
		}
		if C.mkdir(&char(cpath.data), 0o755) != 0 && C.errno != C.EEXIST {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to create store directory')
		}
		if C.stat(&char(cpath.data), st_buf) != 0
			|| (u32(st_buf.st_mode) & u32(0o170000)) != u32(0o040000) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'store path exists and is not a directory')
		}
	} $else {
		if os.is_dir(dir_path) {
			return
		}
		if os.exists(dir_path) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'store path exists and is not a directory')
		}
		os.mkdir_all(dir_path) or {
			errors.destroy_error(err)
			return errors.new_literal(err_io_failed, .unavailable, 'failed to create store directory')
		}
	}
}

$if !windows {
	fn acquire_store_lock_nix(lock_path string) !i32 {
		cpath := c_path_bytes(lock_path)!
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
			return errors.new_literal(err_io_failed, .unavailable, 'failed to open store lock file')
		}
		if C.flock(fd, C.LOCK_EX | C.LOCK_NB) == -1 {
			_ = C.close(fd)
			return errors.new_literal(err_conflict, .conflict, 'store directory is already locked by another writer')
		}
		return fd
	}

	fn release_store_lock_nix(fd i32) {
		if fd >= 0 {
			_ = C.close(fd)
		}
	}

	fn unlink_file_if_exists(file_path string) {
		if file_path == '' {
			return
		}
		cpath := c_path_bytes(file_path) or {
			errors.destroy_error(err)
			return
		}
		_ = C.unlink(&char(cpath.data))
		unsafe { cpath.free() }
	}

	fn os_random_u64_nix() ?u64 {
		fd := C.open(c'/dev/urandom', C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW, 0)
		if fd < 0 {
			return none
		}
		defer {
			_ = C.close(fd)
		}
		mut val := u64(0)
		n := C.read(fd, voidptr(&val), uint(sizeof(u64)))
		if n != C.ptrdiff_t(sizeof(u64)) || val == 0 {
			return none
		}
		return val
	}
} $else {
	fn acquire_store_lock_win(lock_path string) !voidptr {
		wpath := lock_path.to_wide()
		defer {
			unsafe { free(voidptr(wpath)) }
		}
		h := C.CreateFileW(wpath, win_generic_read | win_generic_write, 0, unsafe { nil },
			win_open_always, win_file_attribute_normal, unsafe { nil })
		if h == unsafe { nil } || h == voidptr(-1) {
			return errors.new_literal(err_conflict, .conflict, 'store directory is already locked by another writer')
		}
		return h
	}

	fn release_store_lock_win(h voidptr) {
		if h != unsafe { nil } && h != voidptr(-1) {
			_ = C.CloseHandle(h)
		}
	}

	fn unlink_file_if_exists(file_path string) {
		if file_path != '' && os.exists(file_path) {
			os.rm(file_path) or { errors.destroy_error(err) }
		}
	}
}

fn file_exists_and_size(path string) (bool, u64) {
	$if !windows {
		cpath := c_path_bytes(path) or {
			errors.destroy_error(err)
			return false, 0
		}
		defer {
			unsafe { cpath.free() }
		}
		mut st_buf := unsafe { &C.stat(vcalloc(int(sizeof(C.stat)))) }
		if st_buf == unsafe { nil } {
			return false, 0
		}
		defer {
			unsafe { free(voidptr(st_buf)) }
		}
		if C.stat(&char(cpath.data), st_buf) != 0 {
			return false, 0
		}
		return true, u64(st_buf.st_size)
	} $else {
		if !os.exists(path) {
			return false, 0
		}
		return true, os.file_size(path)
	}
}

fn current_pid_u64() u64 {
	return u64(os.getpid())
}
