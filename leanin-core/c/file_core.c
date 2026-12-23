/* The native regular-file core for `LeanIn.FS.File`.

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
     bytes 56..63  reserved zero */

#define _FILE_OFFSET_BITS 64

#include <lean/lean.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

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
  memset(p, 0, 64);
  uint64_t tag = S_ISREG(st.st_mode) ? 0u : S_ISDIR(st.st_mode) ? 1u : S_ISLNK(st.st_mode) ? 2u : 3u;
  file_put_u64le(p + 0, tag);
  file_put_u64le(p + 8, (uint64_t)st.st_size);
  file_put_u64le(p + 16, (uint64_t)st.st_mode);
  file_put_u64le(p + 24, (uint64_t)st.st_ino);
  file_put_u64le(p + 32, (uint64_t)st.st_dev);
  file_put_i64le(p + 40, (int64_t)st.st_mtim.tv_sec);
  file_put_i64le(p + 48, (int64_t)st.st_mtim.tv_nsec);
  lean_dec(out);
  return file_i64_result(0);
}

LEAN_EXPORT lean_object *np_file_close(uint32_t fd) {
  if (!file_fd_valid(fd)) return file_errno_result(EBADF);
  int r = close((int)fd);
  if (r < 0) return file_errno_result(errno);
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
