/* In-process local loopback TCP fixture for the pinned receive S2 contracts,
 * tests/pinned-recv-contract.md.
 *
 * One listener on 127.0.0.1 with an ephemeral port and a dedicated accept thread, plus outbound
 * loopback clients. Every connection is held in a slot and named by its index. The Lean caller
 * drives each slot directly: write bytes, shut the write side down for a clean EOF, abort with
 * SO_LINGER reset, or close. The accept thread and slot allocation synchronize on a condition
 * variable; there is no elapsed sleep and the fixture never reaches a non-loopback address.
 */
#include <lean/lean.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define PR_BF_MAX_SLOTS 128

static int g_listen_fd = -1;
static int g_slot_fd[PR_BF_MAX_SLOTS];
static int g_slot_count = 0;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;

static void *accept_loop(void *unused) {
  (void)unused;
  for (;;) {
    int fd = accept(g_listen_fd, NULL, NULL);
    if (fd < 0) continue;
    pthread_mutex_lock(&g_lock);
    if (g_slot_count < PR_BF_MAX_SLOTS) {
      g_slot_fd[g_slot_count++] = fd;
    } else {
      close(fd);
    }
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
  }
  return NULL;
}

/* Wait for the accepted connection at `slot`; the accept thread signals under the mutex. */
static int slot_fd(uint32_t slot) {
  int fd = -1;
  pthread_mutex_lock(&g_lock);
  while (g_slot_count <= (int)slot) {
    pthread_cond_wait(&g_cond, &g_lock);
  }
  fd = g_slot_fd[slot];
  pthread_mutex_unlock(&g_lock);
  return fd;
}

/* Reserve a fresh slot for an outbound client and return its index. */
static int reserve_slot(void) {
  int idx = -1;
  pthread_mutex_lock(&g_lock);
  if (g_slot_count < PR_BF_MAX_SLOTS) {
    idx = g_slot_count;
    g_slot_fd[idx] = -1;
    g_slot_count++;
  }
  pthread_mutex_unlock(&g_lock);
  return idx;
}

LEAN_EXPORT lean_object *pr_bf_peer_start(void) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return lean_io_result_mk_ok(lean_box_uint32(0));
  int on = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
  struct sockaddr_in addr;
  socklen_t len = sizeof(addr);
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 64) != 0 ||
      getsockname(fd, (struct sockaddr *)&addr, &len) != 0) {
    close(fd);
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  g_listen_fd = fd;
  pthread_t thread;
  if (pthread_create(&thread, NULL, accept_loop, NULL) != 0) {
    close(fd);
    g_listen_fd = -1;
    return lean_io_result_mk_ok(lean_box_uint32(0));
  }
  pthread_detach(thread);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ntohs(addr.sin_port)));
}

LEAN_EXPORT lean_object *pr_bf_peer_connect(uint32_t port) {
  int idx = reserve_slot();
  if (idx < 0) return lean_io_result_mk_ok(lean_box_uint32(0xffffffffu));
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    pthread_mutex_lock(&g_lock);
    g_slot_fd[idx] = -1;
    pthread_mutex_unlock(&g_lock);
    return lean_io_result_mk_ok(lean_box_uint32(0xffffffffu));
  }
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons((uint16_t)port);
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    close(fd);
    pthread_mutex_lock(&g_lock);
    g_slot_fd[idx] = -1;
    pthread_mutex_unlock(&g_lock);
    return lean_io_result_mk_ok(lean_box_uint32(0xffffffffu));
  }
  pthread_mutex_lock(&g_lock);
  g_slot_fd[idx] = fd;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)idx));
}

LEAN_EXPORT lean_object *pr_bf_peer_write(uint32_t slot, lean_object *text) {
  const char *p = lean_string_cstr(text);
  size_t n = strlen(p);
  int fd = slot_fd(slot);
  int ok = 0;
  if (fd >= 0) {
    size_t sent = 0;
    while (sent < n) {
      ssize_t k = send(fd, p + sent, n - sent, MSG_NOSIGNAL);
      if (k <= 0) break;
      sent += (size_t)k;
    }
    ok = (sent == n) ? 1 : 0;
  }
  lean_dec(text);
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

LEAN_EXPORT lean_object *pr_bf_peer_shutdown(uint32_t slot) {
  int fd = slot_fd(slot);
  int ok = (fd >= 0 && shutdown(fd, SHUT_WR) == 0) ? 1 : 0;
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

LEAN_EXPORT lean_object *pr_bf_peer_abort(uint32_t slot) {
  int fd = slot_fd(slot);
  int ok = 0;
  if (fd >= 0) {
    struct linger lg;
    lg.l_onoff = 1;
    lg.l_linger = 0;
    setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg));
    ok = (close(fd) == 0) ? 1 : 0;
    pthread_mutex_lock(&g_lock);
    if ((int)slot < g_slot_count) g_slot_fd[slot] = -1;
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

LEAN_EXPORT lean_object *pr_bf_peer_close(uint32_t slot) {
  int fd = slot_fd(slot);
  int ok = 0;
  if (fd >= 0) {
    ok = (close(fd) == 0) ? 1 : 0;
    pthread_mutex_lock(&g_lock);
    if ((int)slot < g_slot_count) g_slot_fd[slot] = -1;
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}
