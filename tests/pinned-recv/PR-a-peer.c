/* In-process local loopback peer for the pinned receive contract, tests/pinned-recv-contract.md.
 *
 * One listener on 127.0.0.1 with an ephemeral port and a dedicated accept thread. Accepted
 * connections are kept in accept order and named by their index. The Lean caller drives the peer
 * directly: write a fixed payload, shut down the write side for a clean EOF, or close. The accept
 * thread and the operations synchronize on a condition variable, so no readiness wait is an elapsed
 * sleep and the peer never reaches a non-loopback address.
 */
#include <lean/lean.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define PR_MAX_PAIRS 32

static int g_listen_fd = -1;
static int g_pair_fd[PR_MAX_PAIRS];
static int g_pair_count = 0;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;

static void *accept_loop(void *unused) {
  (void)unused;
  for (;;) {
    int fd = accept(g_listen_fd, NULL, NULL);
    if (fd < 0) continue;
    pthread_mutex_lock(&g_lock);
    if (g_pair_count < PR_MAX_PAIRS) {
      g_pair_fd[g_pair_count++] = fd;
    } else {
      close(fd);
    }
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
  }
  return NULL;
}

/* Wait for the accepted connection at `pair`; the accept thread signals under the mutex. */
static int pair_fd(uint32_t pair) {
  int fd = -1;
  pthread_mutex_lock(&g_lock);
  while (g_pair_count <= (int)pair) {
    pthread_cond_wait(&g_cond, &g_lock);
  }
  fd = g_pair_fd[pair];
  pthread_mutex_unlock(&g_lock);
  return fd;
}

LEAN_EXPORT lean_object *pr_peer_start(void) {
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

LEAN_EXPORT lean_object *pr_peer_write(uint32_t pair, lean_object *text) {
  const char *p = lean_string_cstr(text);
  size_t n = strlen(p);
  int fd = pair_fd(pair);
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

LEAN_EXPORT lean_object *pr_peer_shutdown(uint32_t pair) {
  int fd = pair_fd(pair);
  int ok = (fd >= 0 && shutdown(fd, SHUT_WR) == 0) ? 1 : 0;
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}

LEAN_EXPORT lean_object *pr_peer_close(uint32_t pair) {
  int fd = pair_fd(pair);
  int ok = 0;
  if (fd >= 0) {
    ok = (close(fd) == 0) ? 1 : 0;
    pthread_mutex_lock(&g_lock);
    if ((int)pair < g_pair_count) g_pair_fd[pair] = -1;
    pthread_mutex_unlock(&g_lock);
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)ok));
}
