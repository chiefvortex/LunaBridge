#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#if defined(__GLIBC__) && defined(_FEATURES_H)
#undef _FEATURES_H
#include <features.h>
#endif
#endif

#include "luna_os_shim.h"

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#if defined(__has_include)
#if __has_include(<linux/videodev2.h>)
#include <linux/videodev2.h>
#define LUNA_HAS_V4L2_HDR 1
#endif
#endif
#ifndef LUNA_HAS_V4L2_HDR
/* Minimal V4L2 definitions when musl cross-sysroot omits linux/videodev2.h */
#define V4L2_BUF_TYPE_VIDEO_OUTPUT 2
#define V4L2_FIELD_NONE 1
#define V4L2_PIX_FMT_NV12 0x3231564EU /* 'NV12' */
struct v4l2_pix_format {
  uint32_t width;
  uint32_t height;
  uint32_t pixelformat;
  uint32_t field;
  uint32_t bytesperline;
  uint32_t sizeimage;
  uint32_t colorspace;
  uint32_t priv;
  uint32_t flags;
  uint32_t ycbcr_enc;
  uint32_t quantization;
  uint32_t xfer_func;
};
struct v4l2_format {
  uint32_t type;
  union {
    struct v4l2_pix_format pix;
    uint8_t raw_data[200];
  } fmt;
};
#define VIDIOC_S_FMT _IOWR('V', 5, struct v4l2_format)
#endif
#endif

#define LUNA_ERR UINT64_MAX
#define LUNA_AGAIN (UINT64_MAX - 1ULL)

static pthread_mutex_t g_shim_mu = PTHREAD_MUTEX_INITIALIZER;

static void copy_cstr(const uint8_t *p, uint64_t n, char *dst, size_t dst_cap) {
  size_t m = (size_t)n;
  if (m >= dst_cap) m = dst_cap - 1;
  if (m > 0 && p) memcpy(dst, p, m);
  dst[m] = '\0';
}

/* ---- Processes ----------------------------------------------------------------------- */

#define MAX_PROCS 32
typedef struct {
  int used;
  pid_t pid;
  int in_fd;
  int out_fd;
} luna_proc_t;
static luna_proc_t g_procs[MAX_PROCS];

uint64_t luna_proc_spawn(uint64_t seq, const uint8_t *cmd, uint64_t cmd_len,
                         const uint8_t *args_nul, uint64_t args_len) {
  (void)seq;
  if (!cmd || cmd_len == 0) return 0;
  char cmd_buf[512];
  copy_cstr(cmd, cmd_len, cmd_buf, sizeof(cmd_buf));

  char *argv[64];
  char arg_storage[4096];
  size_t argc = 0;
  argv[argc++] = cmd_buf;
  if (args_nul && args_len > 0) {
    size_t copy_n = (size_t)args_len;
    if (copy_n >= sizeof(arg_storage)) copy_n = sizeof(arg_storage) - 1;
    memcpy(arg_storage, args_nul, copy_n);
    arg_storage[copy_n] = '\0';
    size_t pos = 0;
    while (pos < copy_n && argc < 63) {
      if (arg_storage[pos] != '\0') {
        argv[argc++] = &arg_storage[pos];
        while (pos < copy_n && arg_storage[pos] != '\0') pos++;
      }
      pos++;
    }
  }
  argv[argc] = NULL;

  int p_in[2];
  int p_out[2];
  if (pipe(p_in) != 0) return 0;
  if (pipe(p_out) != 0) {
    close(p_in[0]);
    close(p_in[1]);
    return 0;
  }

  pid_t pid = fork();
  if (pid < 0) {
    close(p_in[0]); close(p_in[1]);
    close(p_out[0]); close(p_out[1]);
    return 0;
  }
  if (pid == 0) {
    dup2(p_in[0], STDIN_FILENO);
    dup2(p_out[1], STDOUT_FILENO);
    close(p_in[0]); close(p_in[1]);
    close(p_out[0]); close(p_out[1]);
    execvp(cmd_buf, argv);
    _exit(127);
  }
  close(p_in[0]);
  close(p_out[1]);

  int flags = fcntl(p_out[0], F_GETFL, 0);
  if (flags >= 0) fcntl(p_out[0], F_SETFL, flags | O_NONBLOCK);

  pthread_mutex_lock(&g_shim_mu);
  uint64_t handle = 0;
  for (int i = 0; i < MAX_PROCS; i++) {
    if (!g_procs[i].used) {
      g_procs[i].used = 1;
      g_procs[i].pid = pid;
      g_procs[i].in_fd = p_in[1];
      g_procs[i].out_fd = p_out[0];
      handle = (uint64_t)(i + 1);
      break;
    }
  }
  pthread_mutex_unlock(&g_shim_mu);
  if (handle == 0) {
    close(p_in[1]);
    close(p_out[0]);
    kill(pid, SIGTERM);
    waitpid(pid, NULL, 0);
  }
  return handle;
}

uint64_t luna_proc_write(uint64_t seq, uint64_t h, const uint8_t *buf, uint64_t len) {
  (void)seq;
  if (h == 0 || h > MAX_PROCS) return LUNA_ERR;
  pthread_mutex_lock(&g_shim_mu);
  int fd = g_procs[h - 1].used ? g_procs[h - 1].in_fd : -1;
  pthread_mutex_unlock(&g_shim_mu);
  if (fd < 0) return LUNA_ERR;
  size_t off = 0;
  while (off < (size_t)len) {
    ssize_t n = write(fd, buf + off, (size_t)len - off);
    if (n > 0) { off += (size_t)n; continue; }
    if (n < 0 && errno == EINTR) continue;
    return off > 0 ? (uint64_t)off : LUNA_ERR;
  }
  return (uint64_t)off;
}

uint64_t luna_proc_close_stdin(uint64_t seq, uint64_t h) {
  (void)seq;
  if (h == 0 || h > MAX_PROCS) return LUNA_ERR;
  pthread_mutex_lock(&g_shim_mu);
  if (g_procs[h - 1].used && g_procs[h - 1].in_fd >= 0) {
    close(g_procs[h - 1].in_fd);
    g_procs[h - 1].in_fd = -1;
  }
  pthread_mutex_unlock(&g_shim_mu);
  return 0;
}

uint64_t luna_proc_read(uint64_t seq, uint64_t h, uint8_t *buf, uint64_t len, uint64_t timeout_ms) {
  (void)seq;
  if (h == 0 || h > MAX_PROCS || !buf || len == 0) return LUNA_ERR;
  pthread_mutex_lock(&g_shim_mu);
  int fd = g_procs[h - 1].used ? g_procs[h - 1].out_fd : -1;
  pthread_mutex_unlock(&g_shim_mu);
  if (fd < 0) return LUNA_ERR;

  if (timeout_ms > 0) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, (int)(timeout_ms > 60000ULL ? 60000 : timeout_ms));
    if (pr == 0) return LUNA_AGAIN;
    if (pr < 0) return errno == EINTR ? LUNA_AGAIN : LUNA_ERR;
  }
  ssize_t n = read(fd, buf, (size_t)len);
  if (n > 0) return (uint64_t)n;
  if (n == 0) return 0;
  if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return LUNA_AGAIN;
  return LUNA_ERR;
}

uint64_t luna_proc_wait(uint64_t seq, uint64_t h, uint64_t kill_first) {
  (void)seq;
  if (h == 0 || h > MAX_PROCS) return LUNA_ERR;
  pthread_mutex_lock(&g_shim_mu);
  if (!g_procs[h - 1].used) {
    pthread_mutex_unlock(&g_shim_mu);
    return LUNA_ERR;
  }
  pid_t pid = g_procs[h - 1].pid;
  int in_fd = g_procs[h - 1].in_fd;
  int out_fd = g_procs[h - 1].out_fd;
  if (kill_first) {
    g_procs[h - 1].used = 0;
    g_procs[h - 1].in_fd = -1;
    g_procs[h - 1].out_fd = -1;
  }
  pthread_mutex_unlock(&g_shim_mu);

  if (kill_first) {
    if (in_fd >= 0) close(in_fd);
    if (out_fd >= 0) close(out_fd);
    kill(pid, SIGTERM);
    int st = 0;
    waitpid(pid, &st, 0);
    return WIFEXITED(st) ? (uint64_t)WEXITSTATUS(st) : 0ULL;
  }
  int st = 0;
  pid_t r = waitpid(pid, &st, WNOHANG);
  if (r == 0) return LUNA_AGAIN;
  pthread_mutex_lock(&g_shim_mu);
  if (g_procs[h - 1].used) {
    if (g_procs[h - 1].in_fd >= 0) close(g_procs[h - 1].in_fd);
    if (g_procs[h - 1].out_fd >= 0) close(g_procs[h - 1].out_fd);
    g_procs[h - 1].used = 0;
  }
  pthread_mutex_unlock(&g_shim_mu);
  if (r < 0) return LUNA_ERR;
  return WIFEXITED(st) ? (uint64_t)WEXITSTATUS(st) : 1ULL;
}

uint64_t luna_proc_find_ffmpeg(uint64_t seq, uint8_t *out_buf, uint64_t cap) {
  (void)seq;
  if (!out_buf || cap == 0) return 0;
  const char *env_ff = getenv("LUNABRIDGE_FFMPEG");
  if (env_ff && env_ff[0] != '\0' && access(env_ff, X_OK) == 0) {
    size_t n = strlen(env_ff);
    if (n <= (size_t)cap) { memcpy(out_buf, env_ff, n); return (uint64_t)n; }
  }
  const char *cands[] = {
    "/opt/homebrew/bin/ffmpeg",
    "/usr/local/bin/ffmpeg",
    "/usr/bin/ffmpeg",
    "/bin/ffmpeg"
  };
  for (size_t i = 0; i < sizeof(cands) / sizeof(cands[0]); i++) {
    if (access(cands[i], X_OK) == 0) {
      size_t n = strlen(cands[i]);
      if (n <= (size_t)cap) { memcpy(out_buf, cands[i], n); return (uint64_t)n; }
    }
  }
  const char *path = getenv("PATH");
  if (path) {
    char copy[4096];
    strncpy(copy, path, sizeof(copy) - 1);
    copy[sizeof(copy) - 1] = '\0';
    char *save = NULL;
    for (char *tok = copy; tok && *tok;) {
      char *colon = strchr(tok, ':');
      if (colon) *colon = '\0';
      char full[1024];
      snprintf(full, sizeof(full), "%s/ffmpeg", tok);
      if (access(full, X_OK) == 0) {
        size_t n = strlen(full);
        if (n <= (size_t)cap) { memcpy(out_buf, full, n); return (uint64_t)n; }
      }
      if (!colon) break;
      tok = colon + 1;
    }
    (void)save;
  }
  return 0;
}

uint64_t luna_proc_find_vt_decoder(uint64_t seq, uint8_t *out_buf, uint64_t cap) {
  (void)seq;
#ifdef __APPLE__
  if (!out_buf || cap == 0) return 0;
  const char *env_vt = getenv("LUNABRIDGE_VT_DECODER");
  if (env_vt && env_vt[0] != '\0' && access(env_vt, X_OK) == 0) {
    size_t n = strlen(env_vt);
    if (n <= (size_t)cap) { memcpy(out_buf, env_vt, n); return (uint64_t)n; }
  }
  const char *cands[] = {
    "./build/luna-vt-decode",
    "/usr/local/bin/luna-vt-decode",
    "/opt/homebrew/bin/luna-vt-decode"
  };
  for (size_t i = 0; i < sizeof(cands) / sizeof(cands[0]); i++) {
    if (access(cands[i], X_OK) == 0) {
      size_t n = strlen(cands[i]);
      if (n <= (size_t)cap) { memcpy(out_buf, cands[i], n); return (uint64_t)n; }
    }
  }
  const char *path = getenv("PATH");
  if (path) {
    char copy[4096];
    strncpy(copy, path, sizeof(copy) - 1);
    copy[sizeof(copy) - 1] = '\0';
    for (char *tok = copy; tok && *tok;) {
      char *colon = strchr(tok, ':');
      if (colon) *colon = '\0';
      char full[1024];
      snprintf(full, sizeof(full), "%s/luna-vt-decode", tok);
      if (access(full, X_OK) == 0) {
        size_t n = strlen(full);
        if (n <= (size_t)cap) { memcpy(out_buf, full, n); return (uint64_t)n; }
      }
      if (!colon) break;
      tok = colon + 1;
    }
  }
#else
  (void)out_buf;
  (void)cap;
#endif
  return 0;
}

/* ---- Network Adapters & Interface-Pinned TCP ----------------------------------------- */

uint64_t luna_net_list_adapters(uint64_t seq, uint8_t *out_buf, uint64_t cap) {
  (void)seq;
  if (!out_buf || cap == 0) return 0;
  struct ifaddrs *ifap = NULL;
  if (getifaddrs(&ifap) != 0 || !ifap) return 0;

  size_t pos = 0;
  for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
    if (!ifa->ifa_name || !ifa->ifa_addr) continue;
    if (ifa->ifa_addr->sa_family != AF_INET) continue;
    unsigned idx = if_nametoindex(ifa->ifa_name);
    char ip[INET_ADDRSTRLEN] = {0};
    struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
    inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof(ip));
    char line[192];
    int n = snprintf(line, sizeof(line), "%u|%s|%s\n", idx, ifa->ifa_name, ip);
    if (n > 0 && pos + (size_t)n <= (size_t)cap) {
      memcpy(out_buf + pos, line, (size_t)n);
      pos += (size_t)n;
    }
  }
  freeifaddrs(ifap);
  return (uint64_t)pos;
}

#define MAX_SOCKS 32
typedef struct {
  int used;
  int fd;
} luna_sock_t;
static luna_sock_t g_socks[MAX_SOCKS];

uint64_t luna_net_connect_pinned(uint64_t seq, const uint8_t *host, uint64_t host_len,
                                 uint64_t port, uint64_t if_index, uint64_t timeout_ms) {
  (void)seq;
  if (!host || host_len == 0 || port == 0 || port > 65535) return 0;
  char host_buf[256];
  copy_cstr(host, host_len, host_buf, sizeof(host_buf));

  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons((uint16_t)port);
  if (inet_pton(AF_INET, host_buf, &addr.sin_addr) != 1) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host_buf, NULL, &hints, &res) != 0 || !res) return 0;
    memcpy(&addr, res->ai_addr, sizeof(addr));
    addr.sin_port = htons((uint16_t)port);
    freeaddrinfo(res);
  }

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 0;

  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

  if (if_index > 0) {
#ifdef __APPLE__
    unsigned int idx = (unsigned int)if_index;
    setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof(idx));
#elif defined(__linux__)
    char ifname[IF_NAMESIZE] = {0};
    if (if_indextoname((unsigned int)if_index, ifname)) {
      setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, ifname, (socklen_t)strlen(ifname));
    }
#endif
  }

  int fl = fcntl(fd, F_GETFL, 0);
  if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

  int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
  if (rc < 0 && errno != EINPROGRESS) {
    close(fd);
    return 0;
  }
  if (rc < 0) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLOUT;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, (int)(timeout_ms == 0 ? 5000 : timeout_ms));
    if (pr <= 0) { close(fd); return 0; }
    int err = 0;
    socklen_t elen = sizeof(err);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0 || err != 0) {
      close(fd);
      return 0;
    }
  }

  pthread_mutex_lock(&g_shim_mu);
  uint64_t handle = 0;
  for (int i = 0; i < MAX_SOCKS; i++) {
    if (!g_socks[i].used) {
      g_socks[i].used = 1;
      g_socks[i].fd = fd;
      handle = (uint64_t)(i + 1);
      break;
    }
  }
  pthread_mutex_unlock(&g_shim_mu);
  if (handle == 0) { close(fd); return 0; }
  return handle;
}

uint64_t luna_net_send_pinned(uint64_t seq, uint64_t h, const uint8_t *buf, uint64_t len) {
  (void)seq;
  if (h == 0 || h > MAX_SOCKS) return LUNA_ERR;
  pthread_mutex_lock(&g_shim_mu);
  int fd = g_socks[h - 1].used ? g_socks[h - 1].fd : -1;
  pthread_mutex_unlock(&g_shim_mu);
  if (fd < 0) return LUNA_ERR;
  ssize_t n = send(fd, buf, (size_t)len, 0);
  if (n >= 0) return (uint64_t)n;
  if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return LUNA_AGAIN;
  return LUNA_ERR;
}

uint64_t luna_net_recv_pinned(uint64_t seq, uint64_t h, uint8_t *buf, uint64_t len, uint64_t timeout_ms) {
  (void)seq;
  if (h == 0 || h > MAX_SOCKS || !buf || len == 0) return LUNA_ERR;
  pthread_mutex_lock(&g_shim_mu);
  int fd = g_socks[h - 1].used ? g_socks[h - 1].fd : -1;
  pthread_mutex_unlock(&g_shim_mu);
  if (fd < 0) return LUNA_ERR;
  if (timeout_ms > 0) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, (int)(timeout_ms > 60000ULL ? 60000 : timeout_ms));
    if (pr == 0) return LUNA_AGAIN;
    if (pr < 0) return errno == EINTR ? LUNA_AGAIN : LUNA_ERR;
  }
  ssize_t n = recv(fd, buf, (size_t)len, 0);
  if (n > 0) return (uint64_t)n;
  if (n == 0) return 0;
  if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return LUNA_AGAIN;
  return LUNA_ERR;
}

uint64_t luna_net_close_pinned(uint64_t seq, uint64_t h) {
  (void)seq;
  if (h == 0 || h > MAX_SOCKS) return 0;
  pthread_mutex_lock(&g_shim_mu);
  if (g_socks[h - 1].used) {
    if (g_socks[h - 1].fd >= 0) close(g_socks[h - 1].fd);
    g_socks[h - 1].used = 0;
    g_socks[h - 1].fd = -1;
  }
  pthread_mutex_unlock(&g_shim_mu);
  return 0;
}

/* ---- POSIX Shared Memory LBR1 FrameRing ---------------------------------------------- */

#define LUNA_RING_MAGIC 0x3142524CU /* 'LBR1' */
#define LUNA_RING_HDR 4096ULL
#define MAX_SHMS 16

typedef struct {
  int32_t magic;
  int32_t version;
  int32_t width;
  int32_t height;
  int32_t stride;
  int32_t frameBytes;
  int32_t slots;
  int32_t reserved;
  int64_t writeSeq;
  int64_t timestampMs;
  int64_t frameIndex;
  int32_t writerPid;
  int32_t reserved2;
  int64_t writerStartMs;
} luna_ring_hdr_t;

typedef struct {
  int used;
  int fd;
  uint8_t *base;
  size_t total_size;
  uint32_t frame_bytes;
  uint32_t slots;
  int64_t seq;
  char name[128];
} luna_shm_t;
static luna_shm_t g_shms[MAX_SHMS];

static void normalize_shm_name(const uint8_t *name, uint64_t len, char *out, size_t cap) {
  char tmp[128];
  copy_cstr(name, len, tmp, sizeof(tmp));
  if (tmp[0] == '/') {
    snprintf(out, cap, "%s", tmp);
  } else {
    snprintf(out, cap, "/%s", tmp);
  }
}

uint64_t luna_shm_create(uint64_t seq, const uint8_t *name, uint64_t name_len,
                         uint32_t width, uint32_t height, uint32_t stride, uint32_t slots) {
  (void)seq;
  if (!name || name_len == 0 || width == 0 || height == 0 || slots == 0) return 0;
  if (stride < width) stride = width;
  uint64_t fb = ((uint64_t)stride * (uint64_t)height * 3ULL) / 2ULL;
  uint64_t total = LUNA_RING_HDR + fb * (uint64_t)slots;
  if (total > 512ULL * 1024ULL * 1024ULL) return 0;

  char shm_name[128];
  normalize_shm_name(name, name_len, shm_name, sizeof(shm_name));
  shm_unlink(shm_name);
  int fd = shm_open(shm_name, O_CREAT | O_RDWR, 0644);
  if (fd < 0) return 0;
  if (ftruncate(fd, (off_t)total) != 0) {
    close(fd);
    shm_unlink(shm_name);
    return 0;
  }
  uint8_t *base = (uint8_t *)mmap(NULL, (size_t)total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (base == MAP_FAILED) {
    close(fd);
    shm_unlink(shm_name);
    return 0;
  }
  memset(base, 0, LUNA_RING_HDR);
  luna_ring_hdr_t *hdr = (luna_ring_hdr_t *)base;
  hdr->magic = (int32_t)LUNA_RING_MAGIC;
  hdr->version = 2;
  hdr->width = (int32_t)width;
  hdr->height = (int32_t)height;
  hdr->stride = (int32_t)stride;
  hdr->frameBytes = (int32_t)fb;
  hdr->slots = (int32_t)slots;
  hdr->writerPid = (int32_t)getpid();
  hdr->writerStartMs = (int64_t)luna_wall_ms(0);
  atomic_thread_fence(memory_order_release);
  hdr->writeSeq = 0;

  pthread_mutex_lock(&g_shim_mu);
  uint64_t handle = 0;
  for (int i = 0; i < MAX_SHMS; i++) {
    if (!g_shms[i].used) {
      g_shms[i].used = 1;
      g_shms[i].fd = fd;
      g_shms[i].base = base;
      g_shms[i].total_size = (size_t)total;
      g_shms[i].frame_bytes = (uint32_t)fb;
      g_shms[i].slots = slots;
      g_shms[i].seq = 0;
      snprintf(g_shms[i].name, sizeof(g_shms[i].name), "%s", shm_name);
      handle = (uint64_t)(i + 1);
      break;
    }
  }
  pthread_mutex_unlock(&g_shim_mu);
  if (handle == 0) {
    munmap(base, (size_t)total);
    close(fd);
    shm_unlink(shm_name);
  }
  return handle;
}

uint64_t luna_shm_write_frame(uint64_t seq, uint64_t h, const uint8_t *nv12, uint64_t len,
                              uint64_t timestamp_ms, uint64_t frame_index) {
  (void)seq;
  if (h == 0 || h > MAX_SHMS || !nv12) return 0;
  pthread_mutex_lock(&g_shim_mu);
  if (!g_shms[h - 1].used) {
    pthread_mutex_unlock(&g_shim_mu);
    return 0;
  }
  uint8_t *base = g_shms[h - 1].base;
  uint32_t fb = g_shms[h - 1].frame_bytes;
  uint32_t slots = g_shms[h - 1].slots;
  int64_t next_seq = g_shms[h - 1].seq + 1;
  g_shms[h - 1].seq = next_seq;
  pthread_mutex_unlock(&g_shim_mu);

  uint32_t slot = (uint32_t)((next_seq - 1) % (int64_t)slots);
  uint8_t *dst = base + LUNA_RING_HDR + (size_t)slot * (size_t)fb;
  size_t copy_n = (size_t)len < (size_t)fb ? (size_t)len : (size_t)fb;
  memcpy(dst, nv12, copy_n);
  if (copy_n < (size_t)fb) memset(dst + copy_n, 0, (size_t)fb - copy_n);

  luna_ring_hdr_t *hdr = (luna_ring_hdr_t *)base;
  hdr->timestampMs = (int64_t)timestamp_ms;
  hdr->frameIndex = (int64_t)frame_index;
  atomic_thread_fence(memory_order_release);
  hdr->writeSeq = next_seq;
  return (uint64_t)next_seq;
}

uint64_t luna_shm_read_seq(uint64_t seq, const uint8_t *name, uint64_t name_len) {
  (void)seq;
  if (!name || name_len == 0) return 0;
  char shm_name[128];
  normalize_shm_name(name, name_len, shm_name, sizeof(shm_name));
  int fd = shm_open(shm_name, O_RDONLY, 0);
  if (fd < 0) return 0;
  uint8_t *base = (uint8_t *)mmap(NULL, LUNA_RING_HDR, PROT_READ, MAP_SHARED, fd, 0);
  close(fd);
  if (base == MAP_FAILED) return 0;
  const luna_ring_hdr_t *hdr = (const luna_ring_hdr_t *)base;
  uint64_t wseq = (hdr->magic == (int32_t)LUNA_RING_MAGIC && hdr->writeSeq > 0)
                    ? (uint64_t)hdr->writeSeq
                    : 0ULL;
  munmap(base, LUNA_RING_HDR);
  return wseq;
}

uint64_t luna_shm_close(uint64_t seq, uint64_t h, uint64_t unlink_shm) {
  (void)seq;
  if (h == 0 || h > MAX_SHMS) return 0;
  pthread_mutex_lock(&g_shim_mu);
  if (g_shms[h - 1].used) {
    munmap(g_shms[h - 1].base, g_shms[h - 1].total_size);
    close(g_shms[h - 1].fd);
    if (unlink_shm) shm_unlink(g_shms[h - 1].name);
    g_shms[h - 1].used = 0;
  }
  pthread_mutex_unlock(&g_shim_mu);
  return 0;
}

/* ---- Linux v4l2loopback Writer ------------------------------------------------------- */

#ifdef __linux__
#define MAX_V4L2 8
static int g_v4l2_fds[MAX_V4L2];
static int g_v4l2_used[MAX_V4L2];
#endif

uint64_t luna_v4l2_open(uint64_t seq, const uint8_t *dev, uint64_t dev_len,
                        uint32_t width, uint32_t height) {
  (void)seq;
#ifdef __linux__
  if (!dev || dev_len == 0 || width == 0 || height == 0) return 0;
  char path[256];
  copy_cstr(dev, dev_len, path, sizeof(path));
  int fd = open(path, O_RDWR);
  if (fd < 0) return 0;
  struct v4l2_format fmt;
  memset(&fmt, 0, sizeof(fmt));
  fmt.type = V4L2_BUF_TYPE_VIDEO_OUTPUT;
  fmt.fmt.pix.width = width;
  fmt.fmt.pix.height = height;
  fmt.fmt.pix.pixelformat = V4L2_PIX_FMT_NV12;
  fmt.fmt.pix.field = V4L2_FIELD_NONE;
  fmt.fmt.pix.bytesperline = width;
  fmt.fmt.pix.sizeimage = (width * height * 3U) / 2U;
  if (ioctl(fd, VIDIOC_S_FMT, &fmt) < 0) {
    close(fd);
    return 0;
  }
  pthread_mutex_lock(&g_shim_mu);
  uint64_t h = 0;
  for (int i = 0; i < MAX_V4L2; i++) {
    if (!g_v4l2_used[i]) {
      g_v4l2_used[i] = 1;
      g_v4l2_fds[i] = fd;
      h = (uint64_t)(i + 1);
      break;
    }
  }
  pthread_mutex_unlock(&g_shim_mu);
  if (h == 0) close(fd);
  return h;
#else
  (void)dev; (void)dev_len; (void)width; (void)height;
  return 0;
#endif
}

uint64_t luna_v4l2_write(uint64_t seq, uint64_t h, const uint8_t *nv12, uint64_t len) {
  (void)seq;
#ifdef __linux__
  if (h == 0 || h > MAX_V4L2 || !nv12 || len == 0) return 0;
  pthread_mutex_lock(&g_shim_mu);
  int fd = g_v4l2_used[h - 1] ? g_v4l2_fds[h - 1] : -1;
  pthread_mutex_unlock(&g_shim_mu);
  if (fd < 0) return 0;
  ssize_t n = write(fd, nv12, (size_t)len);
  return n > 0 ? (uint64_t)n : 0;
#else
  (void)h; (void)nv12; (void)len;
  return 0;
#endif
}

uint64_t luna_v4l2_close(uint64_t seq, uint64_t h) {
  (void)seq;
#ifdef __linux__
  if (h == 0 || h > MAX_V4L2) return 0;
  pthread_mutex_lock(&g_shim_mu);
  if (g_v4l2_used[h - 1]) {
    close(g_v4l2_fds[h - 1]);
    g_v4l2_used[h - 1] = 0;
  }
  pthread_mutex_unlock(&g_shim_mu);
#else
  (void)h;
#endif
  return 0;
}

/* ---- Dynamic NDI v5 Loader (dlopen) -------------------------------------------------- */

typedef struct {
  const char *p_ndi_name;
  const char *p_groups;
  uint8_t clock_video;
  uint8_t clock_audio;
} luna_ndi_send_create_t;

typedef struct {
  int xres;
  int yres;
  int FourCC;
  int frame_rate_N;
  int frame_rate_D;
  float picture_aspect_ratio;
  int frame_format_type;
  int64_t timecode;
  uint8_t *p_data;
  int line_stride_in_bytes;
  const char *p_metadata;
  int64_t timestamp;
} luna_ndi_video_frame_v2_t;

typedef struct {
  uint8_t on_program;
  uint8_t on_preview;
} luna_ndi_tally_t;

typedef uint8_t (*ndi_init_fn)(void);
typedef void *(*ndi_send_create_fn)(const luna_ndi_send_create_t *);
typedef void (*ndi_send_destroy_fn)(void *);
typedef void (*ndi_send_video_v2_fn)(void *, const luna_ndi_video_frame_v2_t *);
typedef uint8_t (*ndi_send_get_tally_fn)(void *, luna_ndi_tally_t *, uint32_t);

static void *g_ndi_dl = NULL;
static ndi_init_fn p_ndi_init = NULL;
static ndi_send_create_fn p_ndi_send_create = NULL;
static ndi_send_destroy_fn p_ndi_send_destroy = NULL;
static ndi_send_video_v2_fn p_ndi_send_video_v2 = NULL;
static ndi_send_get_tally_fn p_ndi_send_get_tally = NULL;

#define MAX_NDI_SENDERS 8
static void *g_ndi_senders[MAX_NDI_SENDERS];

uint64_t luna_ndi_init(uint64_t seq) {
  (void)seq;
  pthread_mutex_lock(&g_shim_mu);
  if (g_ndi_dl) {
    pthread_mutex_unlock(&g_shim_mu);
    return 1;
  }
  const char *cands[] = {
#ifdef __APPLE__
    "libndi.dylib",
    "/usr/local/lib/libndi.dylib",
    "/opt/homebrew/lib/libndi.dylib",
    "/Library/NDI SDK for Apple/lib/macOS/libndi.dylib",
#else
    "libndi.so.5",
    "libndi.so",
    "/usr/local/lib/libndi.so.5",
#endif
    NULL
  };
  void *dl = NULL;
  for (int i = 0; cands[i]; i++) {
    dl = dlopen(cands[i], RTLD_LAZY);
    if (dl) break;
  }
  if (!dl) {
    pthread_mutex_unlock(&g_shim_mu);
    return 0;
  }
  /* ISO C11 union cast avoids -Wpedantic function-pointer cast warning */
  union { void *obj; ndi_init_fn fn; } u_init;
  union { void *obj; ndi_send_create_fn fn; } u_create;
  union { void *obj; ndi_send_destroy_fn fn; } u_destroy;
  union { void *obj; ndi_send_video_v2_fn fn; } u_video;
  union { void *obj; ndi_send_get_tally_fn fn; } u_tally;

  u_init.obj = dlsym(dl, "NDIlib_initialize");
  u_create.obj = dlsym(dl, "NDIlib_send_create");
  u_destroy.obj = dlsym(dl, "NDIlib_send_destroy");
  u_video.obj = dlsym(dl, "NDIlib_send_send_video_v2");
  u_tally.obj = dlsym(dl, "NDIlib_send_get_tally");

  if (!u_init.fn || !u_create.fn || !u_destroy.fn || !u_video.fn || !u_init.fn()) {
    dlclose(dl);
    pthread_mutex_unlock(&g_shim_mu);
    return 0;
  }
  g_ndi_dl = dl;
  p_ndi_init = u_init.fn;
  p_ndi_send_create = u_create.fn;
  p_ndi_send_destroy = u_destroy.fn;
  p_ndi_send_video_v2 = u_video.fn;
  p_ndi_send_get_tally = u_tally.fn;
  pthread_mutex_unlock(&g_shim_mu);
  return 1;
}

uint64_t luna_ndi_create_sender(uint64_t seq, const uint8_t *name, uint64_t name_len) {
  (void)seq;
  if (!p_ndi_send_create && !luna_ndi_init(0)) return 0;
  char nbuf[256];
  copy_cstr(name, name_len, nbuf, sizeof(nbuf));
  luna_ndi_send_create_t cfg;
  cfg.p_ndi_name = nbuf;
  cfg.p_groups = NULL;
  cfg.clock_video = 0;
  cfg.clock_audio = 0;
  void *inst = p_ndi_send_create(&cfg);
  if (!inst) return 0;
  pthread_mutex_lock(&g_shim_mu);
  uint64_t h = 0;
  for (int i = 0; i < MAX_NDI_SENDERS; i++) {
    if (!g_ndi_senders[i]) {
      g_ndi_senders[i] = inst;
      h = (uint64_t)(i + 1);
      break;
    }
  }
  pthread_mutex_unlock(&g_shim_mu);
  if (h == 0) p_ndi_send_destroy(inst);
  return h;
}

uint64_t luna_ndi_send_nv12(uint64_t seq, uint64_t h, const uint8_t *nv12, uint64_t len,
                            uint32_t width, uint32_t height, uint32_t stride,
                            uint32_t fps_num, uint32_t fps_den) {
  (void)seq; (void)len;
  if (!p_ndi_send_video_v2 || h == 0 || h > MAX_NDI_SENDERS || !nv12) return 0;
  pthread_mutex_lock(&g_shim_mu);
  void *inst = g_ndi_senders[h - 1];
  pthread_mutex_unlock(&g_shim_mu);
  if (!inst) return 0;

  luna_ndi_video_frame_v2_t vf;
  memset(&vf, 0, sizeof(vf));
  vf.xres = (int)width;
  vf.yres = (int)height;
  vf.FourCC = (int)('N' | ('V' << 8) | ('1' << 16) | ('2' << 24));
  vf.frame_rate_N = (int)(fps_num ? fps_num : 30);
  vf.frame_rate_D = (int)(fps_den ? fps_den : 1);
  vf.picture_aspect_ratio = height > 0 ? (float)width / (float)height : 1.777778f;
  vf.frame_format_type = 1; /* Progressive */
  vf.timecode = INT64_MAX;  /* NDIlib_send_timecode_synthesize */
  vf.p_data = (uint8_t *)(uintptr_t)nv12;
  vf.line_stride_in_bytes = (int)(stride ? stride : width);
  p_ndi_send_video_v2(inst, &vf);
  return 1;
}

uint64_t luna_ndi_get_tally(uint64_t seq, uint64_t h) {
  (void)seq;
  if (!p_ndi_send_get_tally || h == 0 || h > MAX_NDI_SENDERS) return 0;
  pthread_mutex_lock(&g_shim_mu);
  void *inst = g_ndi_senders[h - 1];
  pthread_mutex_unlock(&g_shim_mu);
  if (!inst) return 0;
  luna_ndi_tally_t t = {0, 0};
  if (!p_ndi_send_get_tally(inst, &t, 0)) return 0;
  return (t.on_program ? 1ULL : 0ULL) | (t.on_preview ? 2ULL : 0ULL);
}

uint64_t luna_ndi_destroy_sender(uint64_t seq, uint64_t h) {
  (void)seq;
  if (h == 0 || h > MAX_NDI_SENDERS) return 0;
  pthread_mutex_lock(&g_shim_mu);
  void *inst = g_ndi_senders[h - 1];
  g_ndi_senders[h - 1] = NULL;
  pthread_mutex_unlock(&g_shim_mu);
  if (inst && p_ndi_send_destroy) p_ndi_send_destroy(inst);
  return 0;
}

/* ---- OS & File Helpers --------------------------------------------------------------- */

uint64_t luna_os_kind(uint64_t seq) {
  (void)seq;
#ifdef __APPLE__
  return 1ULL;
#elif defined(__linux__)
  return 2ULL;
#else
  return 0ULL;
#endif
}

uint64_t luna_sleep_ms(uint64_t seq, uint64_t ms) {
  (void)seq;
  struct timespec ts;
  ts.tv_sec = (time_t)(ms / 1000ULL);
  ts.tv_nsec = (long)((ms % 1000ULL) * 1000000ULL);
  nanosleep(&ts, NULL);
  return 0;
}

uint64_t luna_wall_ms(uint64_t seq) {
  (void)seq;
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

uint64_t luna_pid(uint64_t seq) {
  (void)seq;
  return (uint64_t)getpid();
}

uint64_t luna_file_write_abs(uint64_t seq, const uint8_t *path, uint64_t path_len,
                             const uint8_t *data, uint64_t data_len) {
  (void)seq;
  if (!path || path_len == 0) return LUNA_ERR;
  char pbuf[1024];
  copy_cstr(path, path_len, pbuf, sizeof(pbuf));
  int fd = open(pbuf, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return LUNA_ERR;
  size_t off = 0;
  while (off < (size_t)data_len) {
    ssize_t n = write(fd, data + off, (size_t)data_len - off);
    if (n > 0) { off += (size_t)n; continue; }
    if (n < 0 && errno == EINTR) continue;
    close(fd);
    return LUNA_ERR;
  }
  close(fd);
  return (uint64_t)off;
}

uint64_t luna_file_read_abs(uint64_t seq, const uint8_t *path, uint64_t path_len,
                            uint8_t *out, uint64_t cap) {
  (void)seq;
  if (!path || path_len == 0 || !out || cap == 0) return LUNA_ERR;
  char pbuf[1024];
  copy_cstr(path, path_len, pbuf, sizeof(pbuf));
  int fd = open(pbuf, O_RDONLY);
  if (fd < 0) return LUNA_ERR;
  size_t off = 0;
  while (off < (size_t)cap) {
    ssize_t n = read(fd, out + off, (size_t)cap - off);
    if (n > 0) { off += (size_t)n; continue; }
    if (n == 0) break;
    if (errno == EINTR) continue;
    close(fd);
    return LUNA_ERR;
  }
  close(fd);
  return (uint64_t)off;
}
