/* The native file core for `LeanIn.FS.File` and `LeanIn.FS.Namespace`.

   Thin libc-only POSIX wrappers over `open`/`pread`/`pwrite`/`write`/`fsync`/`fdatasync`/`ftruncate`/
   `fstat`/`close`. No handle state machine, no scheduling, no buffering, no mutex and no libuv/pthread
   dependency lives here: the Lean `LeanIn.FS.Bridge` owns admission, close-once sequencing, the caller-owned
   `BlockingPool` and error mapping.

   Result convention: every wrapper returns a Lean `Int64` inside the IO-result envelope. A non-negative value
   is success (a descriptor, an accepted byte count, or `0` for the unit-shaped calls), and a negative value is
   `-errno` with the native positive `errno` (`-EPERM`, `-EINVAL`, ...).

   Retry policy: `pread`/`pwrite`/`write`/`fsync`/`fdatasync` retry `EINTR` in place (pread/pwrite preserve
   their explicit offset). `open`, `fstat`, `ftruncate` and `close` do not retry; `close` is attempted exactly
   once and the descriptor is treated as gone on every return path.

   Open policy: the abstract `access` value is `0` read-only, `1` write-only, `2` read-write; the abstract
   `opts` bits are `1` append, `2` create, `4` exclusive, `8` truncate. Unknown access values or option bits
   are refused with `-EINVAL` before any syscall. `O_CLOEXEC | O_NONBLOCK` are always ORed in. After a successful
   `open`, `fstat` requires `S_ISREG`; a directory is closed once and refused `-EISDIR`, any other non-regular
   file (FIFO, socket, device) is closed once and refused `-EINVAL`, and an `fstat` failure is closed once and
   reports `-errno`.

   `np_file_fstat` writes a fixed 64-byte little-endian record into the caller-provided fresh buffer:
     bytes  0..7   type tag (0 file, 1 directory, 2 symlink, 3 other)
     bytes  8..15  size
     bytes 16..23  mode
     bytes 24..31  inode
     bytes 32..39  device
     bytes 40..47  mtime seconds (signed)
     bytes 48..55  mtime nanoseconds (signed)
     bytes 56..63  reserved zero

   Namespace wrappers (`np_file_stat`, `np_file_dir_*`, `np_file_mkdir`, `np_file_unlink`,
   `np_file_rmdir`, `np_file_rename`, `np_file_link`, `np_file_symlink`, `np_file_readlink`,
   `np_file_realpath`, `np_file_chmod`, `np_file_sync_dir`) are thin libc-only path calls with the
   same `-errno` convention. The directory snapshot uses an opaque job-local `DIR*` handle cast to a
   non-negative `Int64`; it never leaves its job and is always `closedir`ed on every path. `realpath`
   frees its native allocation before returning. No wrapper retries `EINTR` except `np_file_sync_dir`'s
   `fsync`; `close`/`closedir` are attempted once on every path. */

#define _FILE_OFFSET_BITS 64

#include <lean/lean.h>

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef O_DIRECTORY
#define O_DIRECTORY 0
#endif

static lean_object *file_i64_result(int64_t value) {
  return lean_io_result_mk_ok(lean_box_uint64((uint64_t)value));
}

static int64_t file_neg_errno(int err) {
  if (err <= 0) err = EIO;
  return -((int64_t)err);
}

static lean_object *file_errno_result(int err) {
  return file_i64_result(file_neg_errno(err));
}

static int file_fd_valid(uint32_t fd) {
  return fd <= (uint32_t)INT_MAX;
}

static void file_put_u64le(unsigned char *p, uint64_t v) {
  for (int i = 0; i < 8; i++) p[i] = (unsigned char)(v >> (8 * i));
}

static void file_put_i64le(unsigned char *p, int64_t v) {
  file_put_u64le(p, (uint64_t)v);
}

/* Write the fixed 64-byte little-endian stat record shared by `fstat` and `stat`/`lstat`. */
static void file_put_stat_record(unsigned char *p, const struct stat *st) {
  memset(p, 0, 64);
  uint64_t tag = S_ISREG(st->st_mode) ? 0u : S_ISDIR(st->st_mode) ? 1u : S_ISLNK(st->st_mode) ? 2u : 3u;
  file_put_u64le(p + 0, tag);
  file_put_u64le(p + 8, (uint64_t)st->st_size);
  file_put_u64le(p + 16, (uint64_t)st->st_mode);
  file_put_u64le(p + 24, (uint64_t)st->st_ino);
  file_put_u64le(p + 32, (uint64_t)st->st_dev);
  file_put_i64le(p + 40, (int64_t)st->st_mtim.tv_sec);
  file_put_i64le(p + 48, (int64_t)st->st_mtim.tv_nsec);
}

LEAN_EXPORT lean_object *np_file_open(b_lean_obj_arg path, uint32_t access, uint32_t opts,
                                      uint32_t mode) {
  int base;
  switch (access) {
    case 0u: base = O_RDONLY; break;
    case 1u: base = O_WRONLY; break;
    case 2u: base = O_RDWR; break;
    default: return file_errno_result(EINVAL);
  }
  if ((opts & ~(uint32_t)0xFu) != 0u) return file_errno_result(EINVAL);
  int flags = base;
  if (opts & 1u) flags |= O_APPEND;
  if (opts & 2u) flags |= O_CREAT;
  if (opts & 4u) flags |= O_EXCL;
  if (opts & 8u) flags |= O_TRUNC;
  flags |= O_CLOEXEC | O_NONBLOCK;
  const char *p = lean_string_cstr(path);
  int fd = open(p, flags, (mode_t)mode);
  if (fd < 0) return file_errno_result(errno);
  struct stat st;
  if (fstat(fd, &st) != 0) {
    int err = errno;
    (void)close(fd);
    return file_errno_result(err);
  }
  if (S_ISDIR(st.st_mode)) {
    (void)close(fd);
    return file_errno_result(EISDIR);
  }
  if (!S_ISREG(st.st_mode)) {
    (void)close(fd);
    return file_errno_result(EINVAL);
  }
  return file_i64_result((int64_t)fd);
}

LEAN_EXPORT lean_object *np_file_pread(uint32_t fd, uint64_t offset, lean_obj_arg buf,
                                       uint32_t maxBytes) {
  if (!file_fd_valid(fd) || offset > (uint64_t)INT64_MAX) {
    lean_dec(buf);
    return file_errno_result(EINVAL);
  }
  size_t buf_size = lean_sarray_size(buf);
  if ((size_t)maxBytes > buf_size) {
    lean_dec(buf);
    return file_errno_result(EINVAL);
  }
  unsigned char *p = lean_sarray_cptr(buf);
  ssize_t r;
  do {
    r = pread((int)fd, p, (size_t)maxBytes, (off_t)offset);
  } while (r < 0 && errno == EINTR);
  int64_t out = r < 0 ? file_neg_errno(errno) : (int64_t)r;
  lean_dec(buf);
  return file_i64_result(out);
}

LEAN_EXPORT lean_object *np_file_pwrite(uint32_t fd, uint64_t offset, b_lean_obj_arg bytes) {
  if (!file_fd_valid(fd) || offset > (uint64_t)INT64_MAX)
    return file_errno_result(EINVAL);
  size_t n = lean_sarray_size(bytes);
  const unsigned char *p = lean_sarray_cptr(bytes);
  ssize_t r;
  do {
    r = pwrite((int)fd, p, n, (off_t)offset);
  } while (r < 0 && errno == EINTR);
  return file_i64_result(r < 0 ? file_neg_errno(errno) : (int64_t)r);
}

LEAN_EXPORT lean_object *np_file_write(uint32_t fd, b_lean_obj_arg bytes) {
  if (!file_fd_valid(fd)) return file_errno_result(EBADF);
  size_t n = lean_sarray_size(bytes);
  const unsigned char *p = lean_sarray_cptr(bytes);
  ssize_t r;
  do {
    r = write((int)fd, p, n);
  } while (r < 0 && errno == EINTR);
  return file_i64_result(r < 0 ? file_neg_errno(errno) : (int64_t)r);
}

static lean_object *file_sync_call(uint32_t fd, int data_only) {
  if (!file_fd_valid(fd)) return file_errno_result(EBADF);
  int r;
  do {
    r = data_only ? fdatasync((int)fd) : fsync((int)fd);
  } while (r < 0 && errno == EINTR);
  if (r < 0) return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_fsync(uint32_t fd) {
  return file_sync_call(fd, 0);
}

LEAN_EXPORT lean_object *np_file_fdatasync(uint32_t fd) {
  return file_sync_call(fd, 1);
}

LEAN_EXPORT lean_object *np_file_ftruncate(uint32_t fd, uint64_t length) {
  if (!file_fd_valid(fd) || length > (uint64_t)INT64_MAX)
    return file_errno_result(EINVAL);
  int r = ftruncate((int)fd, (off_t)length);
  if (r < 0) return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_fstat(uint32_t fd, lean_obj_arg out) {
  if (lean_sarray_size(out) < 64) {
    lean_dec(out);
    return file_errno_result(EINVAL);
  }
  if (!file_fd_valid(fd)) {
    lean_dec(out);
    return file_errno_result(EBADF);
  }
  struct stat st;
  if (fstat((int)fd, &st) != 0) {
    int err = errno;
    lean_dec(out);
    return file_errno_result(err);
  }
  unsigned char *p = lean_sarray_cptr(out);
  file_put_stat_record(p, &st);
  lean_dec(out);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_close(uint32_t fd) {
  if (!file_fd_valid(fd)) return file_errno_result(EBADF);
  int r = close((int)fd);
  if (r < 0) return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_stat(b_lean_obj_arg path, uint8_t follow, lean_obj_arg out) {
  if (lean_sarray_size(out) < 64) {
    lean_dec(out);
    return file_errno_result(EINVAL);
  }
  const char *p = lean_string_cstr(path);
  struct stat st;
  int r = follow ? stat(p, &st) : lstat(p, &st);
  if (r != 0) {
    int err = errno;
    lean_dec(out);
    return file_errno_result(err);
  }
  unsigned char *o = lean_sarray_cptr(out);
  file_put_stat_record(o, &st);
  lean_dec(out);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_dir_open(b_lean_obj_arg path) {
  const char *p = lean_string_cstr(path);
  DIR *d = opendir(p);
  if (d == NULL) return file_errno_result(errno);
  uint64_t h = (uint64_t)(uintptr_t)d;
  if (h == 0 || h > (uint64_t)INT64_MAX) {
    (void)closedir(d);
    return file_errno_result(EIO);
  }
  return file_i64_result((int64_t)h);
}

LEAN_EXPORT lean_object *np_file_dir_next(int64_t handle, lean_obj_arg out) {
  if (handle <= 0) {
    lean_dec(out);
    return file_errno_result(EINVAL);
  }
  if (lean_sarray_size(out) < 272) {
    lean_dec(out);
    return file_errno_result(EINVAL);
  }
  DIR *dir = (DIR *)(uintptr_t)(uint64_t)handle;
  struct dirent *de = NULL;
  for (;;) {
    errno = 0;
    de = readdir(dir);
    if (de == NULL) {
      int err = errno;
      lean_dec(out);
      if (err != 0) return file_errno_result(err);
      return file_i64_result(0);
    }
    if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
    break;
  }
  size_t len = strlen(de->d_name);
  if (len > 255) {
    lean_dec(out);
    return file_errno_result(ENAMETOOLONG);
  }
  unsigned char *p = lean_sarray_cptr(out);
  memset(p, 0, 272);
  uint64_t tag = 4u;
#ifdef DT_UNKNOWN
  if (de->d_type == DT_REG) tag = 0u;
  else if (de->d_type == DT_DIR) tag = 1u;
  else if (de->d_type == DT_LNK) tag = 2u;
  else if (de->d_type != DT_UNKNOWN) tag = 3u;
#else
  if (de->d_type == DT_REG) tag = 0u;
  else if (de->d_type == DT_DIR) tag = 1u;
  else if (de->d_type == DT_LNK) tag = 2u;
#endif
  file_put_u64le(p + 0, tag);
  file_put_u64le(p + 8, (uint64_t)len);
  memcpy(p + 16, de->d_name, len);
  lean_dec(out);
  return file_i64_result(1);
}

LEAN_EXPORT lean_object *np_file_dir_close(int64_t handle) {
  if (handle <= 0) return file_errno_result(EINVAL);
  DIR *dir = (DIR *)(uintptr_t)(uint64_t)handle;
  if (closedir(dir) != 0) return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_mkdir(b_lean_obj_arg path, uint32_t mode) {
  if (mkdir(lean_string_cstr(path), (mode_t)mode) != 0)
    return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_unlink(b_lean_obj_arg path) {
  if (unlink(lean_string_cstr(path)) != 0) return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_rmdir(b_lean_obj_arg path) {
  if (rmdir(lean_string_cstr(path)) != 0) return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_rename(b_lean_obj_arg old_path, b_lean_obj_arg new_path) {
  if (rename(lean_string_cstr(old_path), lean_string_cstr(new_path)) != 0)
    return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_link(b_lean_obj_arg existing, b_lean_obj_arg new_path) {
  if (link(lean_string_cstr(existing), lean_string_cstr(new_path)) != 0)
    return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_symlink(b_lean_obj_arg target, b_lean_obj_arg link_path) {
  if (symlink(lean_string_cstr(target), lean_string_cstr(link_path)) != 0)
    return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_readlink(b_lean_obj_arg path, lean_obj_arg out) {
  size_t cap = lean_sarray_size(out);
  if (cap == 0) {
    lean_dec(out);
    return file_errno_result(EINVAL);
  }
  const char *p = lean_string_cstr(path);
  unsigned char *buf = lean_sarray_cptr(out);
  ssize_t r = readlink(p, (char *)buf, cap);
  if (r < 0) {
    int err = errno;
    lean_dec(out);
    return file_errno_result(err);
  }
  lean_dec(out);
  if ((size_t)r >= cap) return file_errno_result(ENAMETOOLONG);
  return file_i64_result((int64_t)r);
}

LEAN_EXPORT lean_object *np_file_realpath(b_lean_obj_arg path, lean_obj_arg out) {
  const char *p = lean_string_cstr(path);
  char *resolved = realpath(p, NULL);
  if (resolved == NULL) {
    int err = errno;
    lean_dec(out);
    return file_errno_result(err);
  }
  size_t len = strlen(resolved);
  size_t cap = lean_sarray_size(out);
  if (len + 1 > cap) {
    free(resolved);
    lean_dec(out);
    return file_errno_result(ENAMETOOLONG);
  }
  memcpy(lean_sarray_cptr(out), resolved, len);
  free(resolved);
  lean_dec(out);
  return file_i64_result((int64_t)len);
}

LEAN_EXPORT lean_object *np_file_chmod(b_lean_obj_arg path, uint32_t mode) {
  if (chmod(lean_string_cstr(path), (mode_t)mode) != 0)
    return file_errno_result(errno);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_sync_dir(b_lean_obj_arg path) {
  const char *p = lean_string_cstr(path);
  int fd = open(p, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (fd < 0) return file_errno_result(errno);
  int err = 0;
  for (;;) {
    if (fsync(fd) == 0) break;
    if (errno == EINTR) continue;
    err = errno;
    break;
  }
  int close_err = 0;
  if (close(fd) != 0) close_err = errno;
  if (err != 0) return file_errno_result(err);
  if (close_err != 0) return file_errno_result(close_err);
  return file_i64_result(0);
}

LEAN_EXPORT uint32_t np_file_errno_einval(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)EINVAL;
}
LEAN_EXPORT uint32_t np_file_errno_eisdir(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)EISDIR;
}
LEAN_EXPORT uint32_t np_file_errno_ebadf(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)EBADF;
}
LEAN_EXPORT uint32_t np_file_errno_eio(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)EIO;
}
LEAN_EXPORT uint32_t np_file_errno_enoent(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)ENOENT;
}
LEAN_EXPORT uint32_t np_file_errno_eexist(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)EEXIST;
}
LEAN_EXPORT uint32_t np_file_errno_enotdir(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)ENOTDIR;
}
LEAN_EXPORT uint32_t np_file_errno_enotempty(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)ENOTEMPTY;
}
LEAN_EXPORT uint32_t np_file_errno_eloop(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)ELOOP;
}
LEAN_EXPORT uint32_t np_file_errno_enametoolong(uint32_t ignored) {
  (void)ignored;
  return (uint32_t)ENAMETOOLONG;
}

LEAN_EXPORT lean_object *np_file_error_message(uint32_t errno_value) {
  char buf[256];
  int e = (int)errno_value;
  if (e < 0) e = -e;
  if (e <= 0) {
    return lean_io_result_mk_ok(lean_mk_string("unknown error"));
  }
#if defined(__GLIBC__) && defined(_GNU_SOURCE)
  char *msg = strerror_r(e, buf, sizeof(buf));
  if (msg == NULL) {
    snprintf(buf, sizeof(buf), "errno %d", e);
  } else if (msg != buf) {
    snprintf(buf, sizeof(buf), "%s", msg);
  }
#else
  if (strerror_r(e, buf, sizeof(buf)) != 0) {
    snprintf(buf, sizeof(buf), "errno %d", e);
  }
#endif
  buf[sizeof(buf) - 1] = '\0';
  return lean_io_result_mk_ok(lean_mk_string(buf));
}
