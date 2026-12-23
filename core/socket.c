/*
 * The socket table core/socket.h declares.
 */

/* accept4, and SOCK_CLOEXEC with it, are extensions on Linux; macOS
 * has neither, and gets their effect through fcntl (`made`). */
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
/* RFC 3542's IPv6 socket options (IPV6_RECVHOPLIMIT) in place of RFC
 * 2292's. */
#define __APPLE_USE_RFC_3542
#else
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <poll.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <time.h>
#include <unistd.h>
#include <stdio.h>
#if defined(__APPLE__)
#include <libproc.h>
#include <sys/proc_info.h>
#include <sys/sysctl.h>
#endif
#if defined(__linux__)
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <netpacket/packet.h>
#include <sys/syscall.h>
/* fchmodat2 (Linux 6.6), whose number is the same on every target
 * here, as core/syscalls_fs.c has it. */
#ifndef SYS_fchmodat2
#define SYS_fchmodat2 452
#endif
#endif

#include <ares.h>

#include "check.h"
#include "errnos.h"
#include "fail.h"
#include "guard.h"
#include "memory.h"
#include "portable.h"
#include "store.h"
#include "lauxlib.h"
#include "process.h"
#include "socket.h"

/* The longest name a socket file's own name (past its path's last "/")
 * may be: sun_path's size, less the NUL the kernel is handed after it. */
#define SOCKET_NAME_MAX ((lua_Integer)(sizeof ((struct sockaddr_un *)0)->sun_path - 1))

/* Where a socket is. A unix path too long for sun_path is reached from
 * its directory: `directory` names it, and `address` holds the file's
 * own name; `directory` is "" where `address` holds the path whole. */
struct target {
  struct sockaddr_storage address;
  socklen_t length;
  char directory[PATH_MAX];
};

/* libc's numeric parsers differ on leading zeroes and scoped IPv6.
 * Require four decimal octets without leading zeroes, including the IPv4
 * tail of a mapped IPv6 address; IPv6 otherwise uses only hex and colons. */
static bool cosmic_numeric_host (const char *host, size_t size) {
  bool ipv6 = false;
  const char *v4 = host;
  const char *end = host + size;
  for (const char *at = host; at < end; at++) {
    char c = *at;
    if (c == ':') {
      ipv6 = true;
      v4 = at + 1;
    } else if (c != '.' && !(c >= '0' && c <= '9') &&
               !(c >= 'a' && c <= 'f') && !(c >= 'A' && c <= 'F')) {
      return false;
    }
  }
  if (ipv6 && memchr(v4, '.', (size_t)(end - v4)) == NULL) {
    return memchr(host, '.', size) == NULL;
  }
  unsigned octets = 0;
  const char *at = v4;
  while (at < end) {
    const char *start = at;
    unsigned value = 0;
    while (at < end && *at >= '0' && *at <= '9') {
      if (at - start >= 3) return false;
      value = value * 10 + (unsigned)(*at++ - '0');
    }
    if (at == start || value > 255 || (at - start > 1 && *start == '0')) return false;
    octets++;
    if (at == end) return octets == 4;
    if (*at++ != '.' || at == end) return false;
  }
  return false;
}

/* Whether `name` is a numeric address as a "tcp" address's host is,
 * written to `out` as raw bytes of the `*family` it names. */
static bool numeric_literal (const char *name, size_t size, int *family, unsigned char *out) {
  if (!cosmic_numeric_host(name, size)) return false;
  if (strchr(name, ':') == NULL && inet_pton(AF_INET, name, out) == 1) {
    *family = AF_INET;
    return true;
  }
  if (inet_pton(AF_INET6, name, out) == 1) {
    *family = AF_INET6;
    return true;
  }
  return false;
}

/* The "tcp" address of the table at `index` in `*out`: 0, or EINVAL for
 * a host that is no numeric IPv4 or IPv6 address -- a name, a NUL in
 * it, an IPv6 scope -- which a caller may meet at runtime. A host that
 * is no string, or a port that is no integer from 0 to 65535, raises. */
static int tcp_address_of (lua_State *L, int index, struct target *out) {
  lua_getfield(L, index, "port");
  lua_Integer port = lua_isinteger(L, -1) ? lua_tointeger(L, -1) : -1;
  if (port < 0 || port > 65535) {
    return luaL_argerror(L, index, "port must be a whole number from 0 to 65535");
  }
  lua_pop(L, 1);
  lua_getfield(L, index, "host");
  if (lua_type(L, -1) != LUA_TSTRING) return luaL_argerror(L, index, "host must be a string");
  size_t size = 0;
  const char *host = lua_tolstring(L, -1, &size);
  struct sockaddr_in *v4 = (struct sockaddr_in *)&out->address;
  struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&out->address;
  int failure = 0;
  if (!cosmic_numeric_host(host, size)) {
    failure = EINVAL;
  } else if (strchr(host, ':') == NULL && inet_pton(AF_INET, host, &v4->sin_addr) == 1) {
    v4->sin_family = AF_INET;
    v4->sin_port = htons((uint16_t)port);
    out->length = (socklen_t)sizeof *v4;
  } else if (inet_pton(AF_INET6, host, &v6->sin6_addr) == 1) {
    v6->sin6_family = AF_INET6;
    v6->sin6_port = htons((uint16_t)port);
    out->length = (socklen_t)sizeof *v6;
  } else {
    failure = EINVAL;
  }
  lua_pop(L, 1);
  return failure;
}

/* Where the table at `index` says a socket is, in `*out`: 0, or the
 * errno a caller meets at runtime (a path holding a NUL, a directory
 * past PATH_MAX, a file's own name past SOCKET_NAME_MAX, a host that is
 * no numeric address). An address no correct program passes -- a kind
 * the table does not read, a path that is no string or is empty, a port
 * out of range -- raises. Nothing is left on the stack, and nothing of
 * it is kept but the copies in `*out`. */
static int address_of (lua_State *L, int index, struct target *out) {
  /* The argument errors here, and in tcp_address_of, are the raw binding's
   * last line of defence: cosmic.net checks an address first and raises
   * "net: address must be ...", so only a caller of the binding itself
   * meets them, in luaL_argerror's own form. That is decided, not a gap. */
  memset(&out->address, 0, sizeof out->address);
  out->length = 0;
  out->directory[0] = '\0';
  luaL_checktype(L, index, LUA_TTABLE);
  lua_getfield(L, index, "kind");
  const char *kind = lua_tostring(L, -1);
  bool tcp = kind != NULL && strcmp(kind, "tcp") == 0;
  if (!tcp && (kind == NULL || strcmp(kind, "unix") != 0)) {
    return luaL_argerror(L, index, "kind must be \"unix\" or \"tcp\"");
  }
  lua_pop(L, 1);
  if (tcp) return tcp_address_of(L, index, out);
  lua_getfield(L, index, "path");
  if (lua_type(L, -1) != LUA_TSTRING) return luaL_argerror(L, index, "path must be a string");
  const char *path = cosmic_path(L, lua_gettop(L));
  size_t size = lua_rawlen(L, -1);
  if (size == 0) return luaL_argerror(L, index, "path is empty");
  struct sockaddr_un *unix_address = (struct sockaddr_un *)&out->address;
  const char *name = path;
  size_t name_size = size;
  int failure = 0;
  if (path == NULL) {
    failure = EINVAL;
  } else if (size > (size_t)SOCKET_NAME_MAX) {
    /* The kernel would take a path that fills sun_path with no NUL after
     * it, which no other program could name back; one past it is
     * reached from its directory instead. */
    size_t slash = size;
    while (slash > 0 && path[slash - 1] != '/') slash--;
    name = path + slash;
    name_size = size - slash;
    size_t directory_size = slash > 1 ? slash - 1 : slash;
    if (slash == 0 || name_size > (size_t)SOCKET_NAME_MAX ||
        directory_size >= sizeof out->directory) {
      failure = ENAMETOOLONG;
    } else if (name_size == 0) {
      failure = EISDIR;
    } else {
      memcpy(out->directory, path, directory_size);
      out->directory[directory_size] = '\0';
    }
  }
  if (failure == 0) {
    unix_address->sun_family = AF_UNIX;
    memcpy(unix_address->sun_path, name, name_size);
    out->length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + name_size + 1);
  }
  lua_pop(L, 1);
  return failure;
}

/* A numeric UDP address, sharing TCP's numeric-only parser but never
 * accepting a stream or a Unix path. */
static int datagram_address_of (lua_State *L, int index, struct target *out) {
  memset(out, 0, sizeof *out);
  luaL_checktype(L, index, LUA_TTABLE);
  lua_getfield(L, index, "kind");
  size_t size = 0;
  const char *kind = lua_tolstring(L, -1, &size);
  luaL_argcheck(L, kind != NULL && size == 3 && memcmp(kind, "udp", 3) == 0,
    index, "kind must be \"udp\"");
  lua_pop(L, 1);
  return tcp_address_of(L, index, out);
}

/* A directory opened only to be searched: as a bind or an unlink in it
 * needs, with no permission to read it. */
#if defined(O_PATH)
#define DIRECTORY_FLAGS (O_PATH | O_DIRECTORY | O_CLOEXEC)
#elif defined(O_SEARCH)
#define DIRECTORY_FLAGS (O_SEARCH | O_DIRECTORY | O_CLOEXEC)
#else
/* Every target cosmic builds has one (Linux O_PATH, macOS O_SEARCH): a
 * new one without would open the directory to read, which fails EACCES
 * where a bind by its whole path would not, so it is refused here. */
#error "a directory opened to search alone needs O_PATH or O_SEARCH"
#endif

/* Binds `fd` to `target`, or connects it there, with the process in
 * `there`, the directory a long path is reached from, and back where it
 * was before this returns: 0, or why not. No Lua runs between, and the
 * Lua state is this process's one thread, so nothing else meets the
 * directory changed. Neither macOS nor Linux has bindat and connectat
 * (FreeBSD's) to name the directory by its descriptor instead. Where
 * the process cannot return -- its directory no longer searchable --
 * `*stranded` is why, and it is left in `there`; else 0. */
static int reach_from (int fd, int there, const struct target *target, bool binding, int *stranded) {
  const struct sockaddr *address = (const struct sockaddr *)&target->address;
  *stranded = 0;
  int here = open(".", DIRECTORY_FLAGS);
  if (here < 0) return errno;
  int failure = 0;
  if (fchdir(there) != 0) {
    failure = errno;
  } else {
    int done = binding ? bind(fd, address, target->length) : connect(fd, address, target->length);
    if (done != 0) failure = errno;
    if (fchdir(here) != 0) *stranded = errno;
  }
  close(here);
  return failure;
}

/* Binds `fd` to `target`, or connects it there: 0, or why not. A
 * target reached from its directory is reached as [`reach_from`] says,
 * `*stranded` with it. */
static int reach (int fd, const struct target *target, bool binding, int *stranded) {
  const struct sockaddr *address = (const struct sockaddr *)&target->address;
  *stranded = 0;
  if (target->directory[0] == '\0') {
    int done = binding ? bind(fd, address, target->length) : connect(fd, address, target->length);
    return done == 0 ? 0 : errno;
  }
  int there = open(target->directory, DIRECTORY_FLAGS);
  if (there < 0) return errno;
  int failure = reach_from(fd, there, target, binding, stranded);
  close(there);
  return failure;
}

/* Raises for a process [`reach_from`] left in another directory, which
 * no failure returned would tell its caller: every relative path it
 * names from then on would name another file. `why` is the errno of
 * the return. A macro, since no test can reach it: where "." is opened
 * to be searched (O_PATH, O_SEARCH), only a directory made unsearchable
 * between that open and the return strands the process. */
#define STRANDED_ERROR(L, why) \
  luaL_error((L), "the process could not return to its working directory: %s", \
    cosmic_errno_describe((why), NULL))

/* Makes `fd` what every socket of the table is: closed on exec,
 * nonblocking, and, where a send cannot say so itself, failing with EPIPE
 * rather than raising SIGPIPE. 0, or why not. */
static int made (int fd) {
#if !defined(SOCK_CLOEXEC)
  if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) return errno;
  int flags = fcntl(fd, F_GETFL);
  if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) return errno;
#endif
#if defined(SO_NOSIGPIPE)
  int on = 1;
  if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) != 0) return errno;
#endif
  (void)fd;
  return 0;
}

/* Turns Nagle's algorithm off on `fd` where it is a TCP socket: cosmic
 * writes what it means to send now, and a small write held until the
 * peer's delayed ACK (40 ms or more on Linux, about 100 on macOS) costs a
 * chunked reply, a server-sent event or a TLS 1.2 handshake flight that
 * wait each time. A socket of another family has no such option, and its
 * refusal is passed over, as is a TCP one's on a connection already reset
 * (macOS fails with EINVAL). */
static void undelayed (int fd) {
  int on = 1;
  (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
}

/* Where the system names the quiet time before the first keepalive probe
 * TCP_KEEPALIVE (macOS) rather than TCP_KEEPIDLE (Linux). */
#if !defined(TCP_KEEPIDLE) && defined(TCP_KEEPALIVE)
#define TCP_KEEPIDLE TCP_KEEPALIVE
#endif

/* Sets keepalive on the TCP socket `fd`: with `seconds` above 0, once the
 * connection is quiet that long the kernel sends a probe, then one each
 * `seconds` more, and after COSMIC_KEEPALIVE_PROBES unanswered the
 * connection fails ETIMEDOUT, so one whose peer vanished without a FIN
 * or RST ends; 0 turns probes off. A listener's settings pass to each
 * connection it accepts: on Linux by the kernel, on macOS partly, and
 * [`keepalive_inherited`] gives the rest. 0, or why not. */
static int kept_alive (int fd, int seconds) {
  int on = seconds > 0;
  if (setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on) != 0) return errno;
  if (!on) return 0;
  int probes = COSMIC_KEEPALIVE_PROBES;
  if (setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &seconds, sizeof seconds) != 0 ||
      setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &seconds, sizeof seconds) != 0 ||
      setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &probes, sizeof probes) != 0)
    return errno;
  return 0;
}

#if defined(__APPLE__)
/* Gives the connection `fd` that `listener` accepted the listener's
 * keepalive: XNU copies SO_KEEPALIVE, the interval and the count to it,
 * but not the quiet time (TCP_KEEPALIVE), which stays the system's two
 * hours. Linux copies all four, so needs none. A refusal is passed over,
 * as the listener's own was. */
static void keepalive_inherited (int listener, int fd) {
  int on = 0, idle = 0;
  socklen_t size = sizeof on;
  if (getsockopt(listener, SOL_SOCKET, SO_KEEPALIVE, &on, &size) != 0 || !on) return;
  size = sizeof idle;
  if (getsockopt(listener, IPPROTO_TCP, TCP_KEEPIDLE, &idle, &size) != 0 || idle <= 0) return;
  (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof idle);
}
#endif

/* A new socket of `family` and `type`, made as `made` says, or -1 with
 * errno set. A TCP one is [`undelayed`] and [`kept_alive`] at
 * COSMIC_KEEPALIVE_SECONDS. */
static int new_socket (int family, int type) {
#if defined(SOCK_CLOEXEC)
  int fd = socket(family, type | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
#else
  int fd = socket(family, type, 0);
#endif
  if (fd < 0) return -1;
  int failure = made(fd);
  if (failure != 0) {
    close(fd);
    errno = failure;
    return -1;
  }
  if (type == SOCK_STREAM && (family == AF_INET || family == AF_INET6)) {
    undelayed(fd);
    /* Passed over where refused, as Nagle's is: a system that has no
     * keepalive spans (an emulation layer) still connects. */
    (void)kept_alive(fd, COSMIC_KEEPALIVE_SECONDS);
  }
  return fd;
}

#define SOCKET_TYPE "cosmic.socket"

/* What a `Socket` owns: its descriptor, -1 once closed, and for a unix
 * listener a descriptor of its socket file's directory, -1 for none,
 * and the file's own `name` there. The file is the listener's to
 * remove once `made`, while the name is the file `device` and `inode`
 * identify. Named from its directory's descriptor, the file is removed
 * wherever the process has moved to since, and whatever the length of
 * its whole path. */
struct owned {
  int fd;
  int directory;
  bool made;
  dev_t device;
  ino_t inode;
  char name[];
};

/* Removes the file `owned` made while its name is still that file,
 * then closes the descriptor it holds, each once: 0, or the first
 * failure. A file gone already is no failure. The file is read back
 * before the descriptor closes, since the bound socket keeps its inode
 * allocated until then: once it is closed, a file made at the name
 * could be given the removed file's inode number. */
static int released (struct owned *owned) {
  int failure = 0;
  if (owned->directory >= 0) {
    struct stat now;
    if (!owned->made) {
      /* Nothing of the listener's to remove. */
    } else if (fstatat(owned->directory, owned->name, &now, AT_SYMLINK_NOFOLLOW) != 0) {
      if (errno != ENOENT) failure = errno;
    } else if (now.st_dev == owned->device && now.st_ino == owned->inode &&
               unlinkat(owned->directory, owned->name, 0) != 0) {
      failure = errno;
    }
    owned->made = false;
    close(owned->directory);
    owned->directory = -1;
  }
  if (owned->fd >= 0) {
    cosmic_fd_closed(owned->fd);
    if (close(owned->fd) != 0 && failure == 0) failure = errno;
    owned->fd = -1;
  }
  return failure;
}

static int socket_fd (lua_State *L) {
  struct owned *owned = luaL_checkudata(L, 1, SOCKET_TYPE);
  luaL_argcheck(L, owned->fd >= 0, 1, "the socket is closed");
  lua_pushinteger(L, owned->fd);
  return 1;
}

static int socket_close (lua_State *L) {
  int failure = released(luaL_checkudata(L, 1, SOCKET_TYPE));
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
}

/* __close and __gc: what `close` does, with nowhere to say it failed. */
static int socket_release (lua_State *L) {
  released(luaL_checkudata(L, 1, SOCKET_TYPE));
  return 0;
}

/* Pushes a `Socket` that owns nothing yet, with `size` bytes for its
 * name, to be handed what the caller acquires next, so a raise from
 * then on leaves it to the collector. The push may raise; nothing is
 * held yet if so. The metatable is registered only once it is whole, as
 * core/guard.h's is. */
static struct owned *owner_push (lua_State *L, size_t size) {
  struct owned *owned = lua_newuserdatauv(L, sizeof *owned + size, 0);
  owned->fd = -1;
  owned->directory = -1;
  owned->made = false;
  if (luaL_getmetatable(L, SOCKET_TYPE) == LUA_TNIL) {
    lua_pop(L, 1);
    lua_createtable(L, 0, 6);
    lua_pushcfunction(L, socket_fd);
    lua_setfield(L, -2, "fd");
    lua_pushcfunction(L, socket_close);
    lua_setfield(L, -2, "close");
    lua_pushcfunction(L, socket_release);
    lua_setfield(L, -2, "__close");
    lua_pushcfunction(L, socket_release);
    lua_setfield(L, -2, "__gc");
    lua_pushliteral(L, SOCKET_TYPE);
    lua_setfield(L, -2, "__name");
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    lua_pushvalue(L, -1);
    lua_setfield(L, LUA_REGISTRYINDEX, SOCKET_TYPE);
  }
  lua_setmetatable(L, -2);
  return owned;
}

/* Makes the `Socket` for a listener at the unix `target`, in `*out`:
 * it holds the directory its file is to be made in and the file's own
 * name there, both read from `target` alone, the bytes the bind is
 * handed. 0, with the socket pushed; or why not: EISDIR, nothing pushed,
 * for a path that ends in "/", as [`address_of`]'s long one fails; or
 * why its directory could not be opened, the socket pushed, holding
 * nothing, and `*out` untouched. */
static int unix_owner_push (lua_State *L, const struct target *target, struct owned **out) {
  const char *path = ((const struct sockaddr_un *)&target->address)->sun_path;
  char split[sizeof ((struct sockaddr_un *)0)->sun_path];
  const char *directory = target->directory;
  const char *name = path;
  if (directory[0] == '\0') {
    size_t size = strlen(path);
    size_t slash = size;
    while (slash > 0 && path[slash - 1] != '/') slash--;
    size_t directory_size = slash > 1 ? slash - 1 : slash;
    memcpy(split, path, directory_size);
    split[directory_size] = '\0';
    directory = slash == 0 ? "." : split;
    name = path + slash;
  }
  if (name[0] == '\0') return EISDIR;
  size_t name_size = strlen(name);
  struct owned *owned = owner_push(L, name_size + 1);
  memcpy(owned->name, name, name_size + 1);
  owned->directory = open(directory, DIRECTORY_FLAGS);
  if (owned->directory < 0) return errno;
  *out = owned;
  return 0;
}

/* What ended the connection `fd` had in progress (SO_ERROR), once it
 * has ended: 0 once made. */
static int pending (int fd) {
  int failure = 0;
  socklen_t size = sizeof failure;
  if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &size) != 0) return errno;
  return failure;
}

/* Binds `fd` to `target`, or connects it there, as a listener's socket
 * is bound: a long path from the directory `owned` holds, a short one
 * whole. */
static int reached (int fd, const struct owned *owned, const struct target *target, bool binding,
                    int *stranded) {
  return target->directory[0] != '\0'
    ? reach_from(fd, owned->directory, target, binding, stranded)
    : reach(fd, target, binding, stranded);
}

/* Removes the socket file a listener's bind found at its name, where no
 * server answers there: 0 once it is gone (gone already included), or
 * why not: ENOTSOCK for a file that is no socket file, a symlink
 * included, which is never followed; EADDRINUSE where a server answers,
 * or where the name was another file once asked; the connect's own
 * errno where it fails otherwise (EACCES for a file whose bits refuse
 * this user). A connect is the only question a socket file answers: it
 * is refused (ECONNREFUSED) where nothing listens, and a server that
 * listens takes it (or, with a full backlog, fails it EAGAIN on Linux),
 * and sees it end at once. On macOS a full backlog is refused too, so a
 * server too busy to take one more connection reads as none; so does a
 * socket bound by a listener that has not listened yet, on either
 * system: two processes that replace one name at once can take it from
 * each other, unless both hold a lock on the directory, as cosmic.net
 * tries to. The connect is made by the name alone from the directory
 * the listener holds, so it asks the file the reads see. Between the
 * second read and the unlink another process may put its own socket
 * file at the name, and have it removed: only one that may write the
 * directory can, and it could remove this one's too. */
static int stale_removed (const struct owned *owned, const struct target *target, int *stranded) {
  struct stat before;
  if (fstatat(owned->directory, owned->name, &before, AT_SYMLINK_NOFOLLOW) != 0) {
    return errno == ENOENT ? 0 : errno;
  }
  if (!S_ISSOCK(before.st_mode)) return ENOTSOCK;
  struct target named = *target;
  struct sockaddr_un *address = (struct sockaddr_un *)&named.address;
  size_t name_size = strlen(owned->name);
  memset(address->sun_path, 0, sizeof address->sun_path);
  memcpy(address->sun_path, owned->name, name_size);
  named.length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + name_size + 1);
  int probe = new_socket(AF_UNIX, SOCK_STREAM);
  if (probe < 0) return errno;
  int answer = reach_from(probe, owned->directory, &named, false, stranded);
  close(probe);
  /* A process left elsewhere raises; nothing is removed, and nothing is
   * the listener's. */
  if (*stranded != 0) return EADDRINUSE;
  if (answer == ENOENT) return 0;
  if (answer == 0 || answer == EAGAIN || answer == EINPROGRESS) return EADDRINUSE;
  if (answer != ECONNREFUSED) return answer;
  struct stat after;
  if (fstatat(owned->directory, owned->name, &after, AT_SYMLINK_NOFOLLOW) != 0) {
    return errno == ENOENT ? 0 : errno;
  }
  if (after.st_dev != before.st_dev || after.st_ino != before.st_ino) return EADDRINUSE;
  if (unlinkat(owned->directory, owned->name, 0) != 0 && errno != ENOENT) return errno;
  return 0;
}

/* Sets the permission bits of the socket file `owned` made to `mode`,
 * on that file alone: 0, or why not; EEXIST where its name is another
 * file by then. On Linux the file is opened by its name with no link
 * followed and changed through that descriptor (fchmodat2, or, on a
 * kernel before 6.6 or under a filter that knows no fchmodat2, its
 * /proc name), as core/syscalls_fs.c changes a file's. On macOS it is
 * changed by its name, with no link followed, between two reads that
 * must find the same file: one that may write the directory could swap
 * in a hard link to another file of this user's between a read and the
 * change, and have that file changed, so the second read fails it,
 * though only once it is changed. */
static int moded (const struct owned *owned, mode_t mode) {
  struct stat st;
#if defined(__linux__)
  int fd = openat(owned->directory, owned->name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) return errno;
  int failure = fstat(fd, &st) != 0 ? errno : 0;
  if (failure == 0 && (st.st_dev != owned->device || st.st_ino != owned->inode)) failure = EEXIST;
  if (failure == 0 && syscall(SYS_fchmodat2, fd, "", mode, AT_EMPTY_PATH) != 0) {
    failure = errno;
    char name[32];
    if ((failure == ENOSYS || failure == EPERM) &&
        snprintf(name, sizeof name, "/proc/self/fd/%d", fd) < (int)sizeof name) {
      if (chmod(name, mode) == 0) failure = 0;
      else if (errno != ENOENT) failure = errno;
    }
  }
  close(fd);
  return failure;
#else
  if (fstatat(owned->directory, owned->name, &st, AT_SYMLINK_NOFOLLOW) != 0) return errno;
  if (st.st_dev != owned->device || st.st_ino != owned->inode) return EEXIST;
  if (fchmodat(owned->directory, owned->name, mode, AT_SYMLINK_NOFOLLOW) != 0) return errno;
  if (fstatat(owned->directory, owned->name, &st, AT_SYMLINK_NOFOLLOW) != 0) return errno;
  if (st.st_dev != owned->device || st.st_ino != owned->inode) return EEXIST;
  return 0;
#endif
}

COSMIC_SYSCALL(listen, 4) {
  struct target target;
  int failure = address_of(L, 1, &target);
  int backlog = cosmic_checkint(L, 2);
  luaL_argcheck(L, backlog >= 1, 2, "backlog must be at least 1");
  lua_Integer mode = luaL_optinteger(L, 3, -1);
  luaL_argcheck(L, mode >= -1 && mode <= 0777, 3, "mode must be from 0 to 0777");
  bool replace = lua_toboolean(L, 4);
  if (failure != 0) return cosmic_fail(L, failure);
  bool unix_socket = target.address.ss_family == AF_UNIX;
  struct owned *owned = NULL;
  if (!unix_socket) {
    owned = owner_push(L, 0);
  } else {
    failure = unix_owner_push(L, &target, &owned);
    if (failure != 0) return cosmic_fail(L, failure);
  }
  owned->fd = new_socket(target.address.ss_family, SOCK_STREAM);
  if (owned->fd < 0) {
    failure = errno;
    released(owned);
    return cosmic_fail(L, failure);
  }
#if defined(__linux__)
  /* A port left in TIME_WAIT by a listener before this one is taken
   * again, as every server does. Linux alone: on macOS the same option
   * also lets a bind to one address take a port another socket holds
   * on every address, and its traffic with it. */
  int on = 1;
  if (!unix_socket && setsockopt(owned->fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on) != 0) {
    failure = errno;
    released(owned);
    return cosmic_fail(L, failure);
  }
#endif
  /* A long path is bound from the directory the socket holds, the one
   * its file is then read back and removed from. A short one is bound
   * whole, so the kernel keeps its whole name for `ss`, `lsof` and a
   * peer's `getpeername`, which a name alone, bound from the
   * directory, would not give them. */
  int stranded = 0;
  failure = reached(owned->fd, owned, &target, true, &stranded);
  /* A stale socket file is removed, where asked, and the name bound
   * once more: a failed bind leaves the socket unbound. */
  if (failure == EADDRINUSE && unix_socket && replace && stranded == 0) {
    failure = stale_removed(owned, &target, &stranded);
    if (failure == 0 && stranded == 0) failure = reached(owned->fd, owned, &target, true, &stranded);
  }
  /* The file the bind made, read back at once: a file of another kind
   * has taken its name already, and is not the socket's to remove. A
   * process that replaced it with a socket file in that moment would
   * have its file taken for this one's, and removed at close; that
   * stays, since only one that may remove this file from its directory
   * can put another in its place (none can in a sticky one, /tmp, but
   * its owner), and it could remove it any time. Binding at another name
   * and linking it into place would close the moment, but the kernel
   * keeps the name a socket was bound at: `ss`, `lsof` and a peer's
   * `getpeername` would name the other one. So does a short path whose
   * directory was replaced -- renamed away, a symlink on the way
   * retargeted -- between its open and the bind: the file is read back
   * from the directory opened, finds another file or none there, and the
   * bind's own file is left to whoever moved the directory, as it is
   * left where the read back fails at all: a file whose identity was
   * not read is not told from one that took its name, and removing it
   * could remove another's. A process the bind left in another
   * directory reads it back even so, from the directory the socket
   * holds, before it raises. */
  struct stat st;
  if (failure == 0 && unix_socket) {
    if (fstatat(owned->directory, owned->name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
      failure = errno;
    } else if (!S_ISSOCK(st.st_mode)) {
      failure = EEXIST;
    } else {
      owned->made = true;
      owned->device = st.st_dev;
      owned->inode = st.st_ino;
    }
  }
  if (stranded != 0) {
    released(owned);
    return STRANDED_ERROR(L, stranded);
  }
  /* The mode is set before the socket listens, so no connection is
   * made before it holds. */
  if (failure == 0 && unix_socket && mode >= 0) failure = moded(owned, (mode_t)mode);
  if (failure == 0 && listen(owned->fd, backlog) != 0) failure = errno;
  /* A listener that replaced a stale file reads its own back once it
   * listens: another that replaced the name meanwhile, taking this one's
   * file for stale before it listened, would leave it listening at no
   * name, which fails here rather than serve nobody. */
  if (failure == 0 && unix_socket && replace) {
    struct stat now;
    if (fstatat(owned->directory, owned->name, &now, AT_SYMLINK_NOFOLLOW) != 0) {
      failure = errno == ENOENT ? EADDRINUSE : errno;
    } else if (now.st_dev != owned->device || now.st_ino != owned->inode) {
      owned->made = false;
      failure = EADDRINUSE;
    }
  }
  if (failure != 0) {
    released(owned);
    return cosmic_fail(L, failure);
  }
  return 1;
}

/* Whether accept's errno `e` is the failure of one pending connection
 * rather than of the listener, which accept(2) says to handle by taking
 * the next one: ECONNABORTED for a client that reset before it was
 * taken (macOS; Linux hands such a connection over), and on Linux a
 * pending connection's network error. */
#if defined(__linux__)
#define CONNECTION_FAILED(e) \
  ((e) == ECONNABORTED || (e) == EPROTO || (e) == ENETDOWN || \
   (e) == ENOPROTOOPT || (e) == EHOSTDOWN || (e) == ENONET || \
   (e) == EHOSTUNREACH || (e) == ENETUNREACH)
#else
#define CONNECTION_FAILED(e) ((e) == ECONNABORTED || (e) == EPROTO)
#endif

/* How many failed pending connections in a row accept takes before it
 * returns the last failure. It is bounded because the same errno can
 * also be the listener's own and persist: macOS fails with ECONNABORTED
 * every accept on a listener whose receive side is shut down. */
#define ACCEPT_RETRIES 16

COSMIC_SYSCALL(accept, 1) {
  int listener = cosmic_checkfd(L, 1);
  struct owned *owned = owner_push(L, 0);
  int retries = 0;
  int failure = 0;
  for (;;) {
#if defined(SOCK_CLOEXEC)
    owned->fd = accept4(listener, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
#else
    owned->fd = accept(listener, NULL, NULL);
#endif
    if (owned->fd < 0) {
      if (errno == EINTR) continue;
      if (!CONNECTION_FAILED(errno) || ++retries > ACCEPT_RETRIES) break;
      continue;
    }
    failure = made(owned->fd);
    if (failure == 0) break;
    released(owned);
    /* macOS hands over a connection reset before it was taken, whose
     * SO_NOSIGPIPE then fails EINVAL: it is a failed pending connection,
     * passed over for the next, as ECONNABORTED is. */
    if (failure != EINVAL || ++retries > ACCEPT_RETRIES) return cosmic_fail(L, failure);
  }
  if (owned->fd < 0) return cosmic_fail(L, errno);
  /* A listener made elsewhere (adopted, or the sandbox's relay) may lack
   * TCP_NODELAY, which an accepted socket inherits; a unix connection
   * refuses it, which is passed over. */
  undelayed(owned->fd);
#if defined(__APPLE__)
  keepalive_inherited(listener, owned->fd);
#endif
  return 1;
}

/* 0 where the stream socket `fd` is listening, EINVAL where it is not, or
 * why that could not be told. Darwin's getsockopt fails with ENOPROTOOPT for
 * SO_ACCEPTCONN, so its socket's own option word is read through libproc. */
static int listening_state (int fd) {
#if defined(__APPLE__)
  struct socket_fdinfo info;
  int got = proc_pidfdinfo(getpid(), fd, PROC_PIDFDSOCKETINFO, &info, (int)sizeof info);
  if (got < (int)sizeof info) return got < 0 ? errno : EIO;
  return (info.psi.soi_options & SO_ACCEPTCONN) != 0 ? 0 : EINVAL;
#else
  int listening = 0;
  socklen_t size = sizeof listening;
  if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &listening, &size) != 0) return errno;
  return listening ? 0 : EINVAL;
#endif
}

/* 0 where `fd` is a listening TCP stream socket, or why it is not. */
static int adoptable (int fd) {
  int type = 0;
  socklen_t size = sizeof type;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0) return errno;
  if (type != SOCK_STREAM) return EPROTOTYPE;
  int state = listening_state(fd);
  if (state != 0) return state;
  struct sockaddr_storage address;
  socklen_t length = sizeof address;
  memset(&address, 0, sizeof address);
  if (getsockname(fd, (struct sockaddr *)&address, &length) != 0) return errno;
  if (address.ss_family != AF_INET && address.ss_family != AF_INET6) return EAFNOSUPPORT;
  return 0;
}

COSMIC_SYSCALL(adopt, 1) {
  int fd = cosmic_checkfd(L, 1);
  struct owned *owned = owner_push(L, 0);
  /* The copy is what is checked, so a descriptor changed under the
   * caller after the copy is made cannot be what is adopted. */
  owned->fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
  if (owned->fd < 0) return cosmic_fail(L, errno);
  int failure = adoptable(owned->fd);
  if (failure == 0) {
    /* The copy shares the original's open file description, and `accept`
     * must not block a task: the flag is the description's, so the original
     * is nonblocking from here on. */
    int flags = fcntl(owned->fd, F_GETFL);
    if (flags < 0 || fcntl(owned->fd, F_SETFL, flags | O_NONBLOCK) != 0) failure = errno;
  }
  /* Its connections are kept alive as a listener this table made has
   * them, set on the socket the original shares; passed over where
   * refused, as [`new_socket`]'s is. */
  if (failure == 0) (void)kept_alive(owned->fd, COSMIC_KEEPALIVE_SECONDS);
  if (failure != 0) {
    released(owned);
    return cosmic_fail(L, failure);
  }
  return 1;
}

/* Both ends are owned before either descriptor exists, so a raise while
 * the second is made leaks nothing. */
COSMIC_SYSCALL(pair, 0) {
  lua_createtable(L, 2, 0);
  struct owned *first = owner_push(L, 0);
  lua_rawseti(L, -2, 1);
  struct owned *second = owner_push(L, 0);
  lua_rawseti(L, -2, 2);
  int fds[2];
#if defined(SOCK_CLOEXEC)
  int made_pair = socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, fds);
#else
  int made_pair = socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
#endif
  if (made_pair != 0) return cosmic_fail(L, errno);
  first->fd = fds[0];
  second->fd = fds[1];
  int failure = made(fds[0]);
  if (failure == 0) failure = made(fds[1]);
  if (failure != 0) {
    (void)released(first);
    (void)released(second);
    return cosmic_fail(L, failure);
  }
  return 1;
}

COSMIC_SYSCALL(start, 1) {
  struct target target;
  int failure = address_of(L, 1, &target);
  if (failure != 0) return cosmic_fail(L, failure);
  struct owned *owned = owner_push(L, 0);
  owned->fd = new_socket(target.address.ss_family, SOCK_STREAM);
  if (owned->fd < 0) return cosmic_fail(L, errno);
  int stranded = 0;
  failure = reach(owned->fd, &target, false, &stranded);
  if (stranded != 0) {
    released(owned);
    return STRANDED_ERROR(L, stranded);
  }
  if (failure != 0 && failure != EINPROGRESS) {
    released(owned);
    return cosmic_fail(L, failure);
  }
  return 1;
}

COSMIC_SYSCALL(connected, 1) {
  int failure = pending(cosmic_checkfd(L, 1));
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
}

/* Writes the numeric host of `address`, an IPv4 or IPv6 one, to `host`
 * and its port to `*port`: 0, or EAFNOSUPPORT for another family, or
 * inet_ntop's errno. */
static int address_named (const struct sockaddr_storage *address,
                          char host[INET6_ADDRSTRLEN], int *port) {
  const char *named = NULL;
  if (address->ss_family == AF_INET) {
    const struct sockaddr_in *v4 = (const struct sockaddr_in *)address;
    named = inet_ntop(AF_INET, &v4->sin_addr, host, INET6_ADDRSTRLEN);
    *port = ntohs(v4->sin_port);
  } else if (address->ss_family == AF_INET6) {
    const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)address;
    named = inet_ntop(AF_INET6, &v6->sin6_addr, host, INET6_ADDRSTRLEN);
    *port = ntohs(v6->sin6_port);
  } else {
    return EAFNOSUPPORT;
  }
  return named == NULL ? errno : 0;
}

/* Pushes the "tcp" address `address` holds: 1, or what `cosmic_fail`
 * pushes for one of another family, EAFNOSUPPORT. */
static int tcp_pushed (lua_State *L, const struct sockaddr_storage *address,
                       const char *kind) {
  char host[INET6_ADDRSTRLEN];
  int port = 0;
  int failure = address_named(address, host, &port);
  if (failure != 0) return cosmic_fail(L, failure);
  lua_createtable(L, 0, 3);
  lua_pushstring(L, kind);
  lua_setfield(L, -2, "kind");
  lua_pushstring(L, host);
  lua_setfield(L, -2, "host");
  lua_pushinteger(L, port);
  lua_setfield(L, -2, "port");
  return 1;
}

/* Pushes the address `length` bytes of `address` hold, as getsockname
 * or getpeername returned them: 1, or 3 for a family that is neither
 * TCP nor unix. A unix one bound nowhere may have no path, and no
 * family either, and a path's length may count its NUL. */
static int address_pushed (lua_State *L, const struct sockaddr_storage *address,
                           socklen_t length) {
  if (address->ss_family == AF_INET || address->ss_family == AF_INET6) {
    return tcp_pushed(L, address, "tcp");
  }
  const struct sockaddr_un *unix_address = (const struct sockaddr_un *)address;
  size_t offset = offsetof(struct sockaddr_un, sun_path);
  if (address->ss_family != AF_UNIX && !(address->ss_family == 0 && length <= offset)) {
    return cosmic_fail(L, EAFNOSUPPORT);
  }
  size_t size = 0;
  if (length > offset) {
    size_t most = (size_t)length - offset;
    if (most > sizeof unix_address->sun_path) most = sizeof unix_address->sun_path;
    size = strnlen(unix_address->sun_path, most);
  }
  lua_createtable(L, 0, 2);
  lua_pushliteral(L, "unix");
  lua_setfield(L, -2, "kind");
  lua_pushlstring(L, unix_address->sun_path, size);
  lua_setfield(L, -2, "path");
  return 1;
}

COSMIC_SYSCALL(bound, 1) {
  int fd = cosmic_checkfd(L, 1);
  struct sockaddr_storage address;
  socklen_t length = sizeof address;
  memset(&address, 0, sizeof address);
  if (getsockname(fd, (struct sockaddr *)&address, &length) != 0) return cosmic_fail(L, errno);
  if (address.ss_family == AF_INET || address.ss_family == AF_INET6) {
    int type = 0;
    socklen_t size = sizeof type;
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0) return cosmic_fail(L, errno);
    return tcp_pushed(L, &address, type == SOCK_DGRAM ? "udp" : "tcp");
  }
  return address_pushed(L, &address, length);
}

COSMIC_SYSCALL(peer, 1) {
  int fd = cosmic_checkfd(L, 1);
  int type = 0;
  socklen_t size = sizeof type;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0) return cosmic_fail(L, errno);
  if (type != SOCK_STREAM) return cosmic_fail(L, EPROTOTYPE);
  struct sockaddr_storage address;
  socklen_t length = sizeof address;
  memset(&address, 0, sizeof address);
  if (getpeername(fd, (struct sockaddr *)&address, &length) != 0) return cosmic_fail(L, errno);
  return address_pushed(L, &address, length);
}

/* An address as 16 bytes, an IPv4 one mapped into IPv6, so the two
 * families compare as one. */
static void address_bytes (const struct sockaddr_storage *address, unsigned char out[16]) {
  memset(out, 0, 16);
  if (address->ss_family == AF_INET) {
    const struct sockaddr_in *in = (const struct sockaddr_in *)address;
    out[10] = 0xff;
    out[11] = 0xff;
    memcpy(out + 12, &in->sin_addr, 4);
  } else {
    memcpy(out, &((const struct sockaddr_in6 *)address)->sin6_addr, 16);
  }
}

/* An address's port, in network order. */
static uint16_t address_port (const struct sockaddr_storage *address) {
  if (address->ss_family == AF_INET) return ((const struct sockaddr_in *)address)->sin_port;
  return ((const struct sockaddr_in6 *)address)->sin6_port;
}

#if defined(__linux__)
/* The hex of an address as /proc/net/tcp and tcp6 print it -- each 32
 * bits as the host holds them, so an IPv4 one is 8 digits -- into 16
 * bytes; false for text of another length or not hex. */
static bool proc_address (const char *hex, unsigned char out[16]) {
  size_t length = strlen(hex);
  if (length != 8 && length != 32) return false;
  unsigned char raw[16];
  for (size_t word = 0; word < length / 8; word++) {
    char digits[9];
    memcpy(digits, hex + word * 8, 8);
    digits[8] = '\0';
    char *end = NULL;
    unsigned long value = strtoul(digits, &end, 16);
    if (end != digits + 8) return false;
    uint32_t held = (uint32_t)value;
    memcpy(raw + word * 4, &held, 4);
  }
  if (length == 8) {
    memset(out, 0, 16);
    out[10] = 0xff;
    out[11] = 0xff;
    memcpy(out + 12, raw, 4);
  } else {
    memcpy(out, raw, 16);
  }
  return true;
}

/* What one of the kernel's tables says of a connection's far end: the
 * owner and inode of its own socket, and the owner of the listeners that
 * may have accepted it. */
struct proc_found {
  bool connected;
  uid_t connected_uid;
  /* 0 for a connection its listener has yet to accept. */
  unsigned long inode;
  bool listener;
  uid_t listener_uid;
  /* Listeners of more than one user: each may be bound to a device of
   * its own, which the table does not say. */
  bool disputed;
};

/* Whether a listener at `at` may accept a connection whose own end is
 * `there`: at the very address, or at a wildcard that covers it. The
 * IPv4 wildcard covers no IPv6 address: another user may listen at that
 * port there. */
static bool may_accept (const unsigned char at[16], const unsigned char there[16]) {
  static const unsigned char any4[16] = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0, 0, 0, 0 };
  static const unsigned char any6[16] = { 0 };
  if (memcmp(at, there, 16) == 0 || memcmp(at, any6, 16) == 0) return true;
  return memcmp(at, any4, 16) == 0 && memcmp(there, any4, 12) == 0;
}

/* The states of /proc/net/tcp, as Linux's net/tcp_states.h numbers them,
 * that tell a listener, one not connected yet, and a connection no process
 * holds yet from one no process holds any more. */
enum {
  PROC_ESTABLISHED = 1,
  PROC_SYN_SENT = 2,
  PROC_SYN_RECV = 3,
  PROC_CLOSE_WAIT = 8,
  PROC_LISTEN = 10
};

/* Reads `path` (/proc/self/net/tcp or tcp6) for the socket whose own end
 * is `there` and whose far end is `here`, and the listeners at `there`,
 * into `found`: 0, or why the table could not be read. */
static int proc_owner (const char *path, const unsigned char there[16], uint16_t there_port,
                       const unsigned char here[16], uint16_t here_port, struct proc_found *found) {
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return errno == ENOENT ? 0 : errno;
  FILE *table = fdopen(fd, "r");
  if (table == NULL) {
    int failed = errno;
    close(fd);
    return failed;
  }
  char line[512];
  /* The first line names the columns. */
  if (fgets(line, sizeof line, table) == NULL) {
    int failed = ferror(table) ? EIO : 0;
    fclose(table);
    return failed;
  }
  while (fgets(line, sizeof line, table) != NULL) {
    char local[33], remote[33];
    unsigned int local_port = 0, remote_port = 0, state = 0, owner = 0;
    unsigned long inode = 0;
    /* sl, local, remote, state, tx:rx queues, timer, retransmits, uid,
     * timeout, inode. */
    int fields = sscanf(line,
        " %*u: %32[0-9A-Fa-f]:%x %32[0-9A-Fa-f]:%x %x %*x:%*x %*x:%*x %*x %u %*d %lu",
        local, &local_port, remote, &remote_port, &state, &owner, &inode);
    if (fields != 7) continue;
    unsigned char local_bytes[16], remote_bytes[16];
    if (!proc_address(local, local_bytes) || !proc_address(remote, remote_bytes)) continue;
    if (local_port != ntohs(there_port)) continue;
    if (state == PROC_LISTEN) {
      /* A listener always has its socket, and so its owner. */
      if (may_accept(local_bytes, there)) {
        if (found->listener && found->listener_uid != (uid_t)owner) found->disputed = true;
        found->listener = true;
        found->listener_uid = (uid_t)owner;
      }
      continue;
    }
    /* A connection with no inode is no process's, and the kernel may
     * name its owner 0, which is no owner. Only in these states can it be
     * one its listener has yet to accept; in any other its process has
     * closed it, and its owner cannot be told. */
    if (inode == 0 && state != PROC_ESTABLISHED && state != PROC_SYN_RECV &&
        state != PROC_CLOSE_WAIT)
      continue;
    /* One still connecting is no far end of a connection made: it took
     * the port of a far end that is gone. */
    if (state == PROC_SYN_SENT) continue;
    if (remote_port != ntohs(here_port)) continue;
    if (memcmp(local_bytes, there, 16) != 0 || memcmp(remote_bytes, here, 16) != 0) continue;
    found->connected = true;
    found->connected_uid = (uid_t)owner;
    found->inode = inode;
  }
  int failed = ferror(table) ? EIO : 0;
  fclose(table);
  return failed;
}

/* The owner of the TCP socket whose own end is `there` and whose far end
 * is `here`, from the kernel's tables. A connection and its listener are
 * of one family, so each table is judged alone.
 * Where the row names root, `dialed`, whether this end made the
 * connection, says what else to ask. The far end was then a listener's,
 * whose own row is right on every kernel: before Linux 6.17 one not yet
 * accepted is named root's, and so on any is one that SMC accepts for a
 * user, in a kernel thread. An accepted connection's far end made it, and
 * has an inode while its process holds it; without one it has closed,
 * though MPTCP may show it as live until what it sent is read.
 *
 * Root is believed only where two readings in a row agree. A row's state
 * is read before its owner and inode, so one of a socket closed as the
 * row was made can name root in a live connection's state, but the next
 * reading finds the state the close left. */
static int proc_peer (const unsigned char there[16], uint16_t there_port, const unsigned char here[16],
                      uint16_t here_port, bool dialed, uid_t *uid) {
  static const char *const tables[] = { "/proc/self/net/tcp", "/proc/self/net/tcp6" };
  for (size_t at = 0; at < sizeof tables / sizeof tables[0]; at++) {
    struct proc_found found, before;
    memset(&before, 0, sizeof before);
    /* A connection accepted between two readings takes a third. */
    for (int reading = 0; reading < 4; reading++) {
      memset(&found, 0, sizeof found);
      int failed = proc_owner(tables[at], there, there_port, here, here_port, &found);
      if (failed != 0) return failed;
      if (!found.connected) break;
      if (found.connected_uid != 0) {
        *uid = found.connected_uid;
        return 0;
      }
      if (before.connected && before.inode == found.inode) {
        if (dialed ? !found.listener || found.disputed : found.inode == 0) break;
        *uid = dialed ? found.listener_uid : 0;
        return 0;
      }
      before = found;
    }
  }
  return ESRCH;
}
#endif

#if defined(__APPLE__)
/* The records of the sysctl net.inet.tcp.pcblist_n, as Darwin's
 * bsd/netinet/in_pcb.h and bsd/sys/socketvar.h lay them out (packed to
 * 4): each starts with its length and kind, and a connection's socket
 * follows its protocol control block. Only what is read here is named;
 * the rest keeps the offsets. */
#pragma pack(push, 4)
struct pcb_record {
  uint32_t length;
  uint32_t kind;
  uint64_t inpp;
  uint16_t foreign_port;
  uint16_t local_port;
  uint64_t ppcb;
  uint64_t gencnt;
  int flags;
  uint32_t flow;
  unsigned char vflag;
  unsigned char ttl;
  unsigned char protocol;
  /* Unions of 32-bit words in Darwin's: aligned to 4, past a byte of
   * padding. */
  uint32_t foreign[4];
  uint32_t local[4];
};
struct socket_record {
  uint32_t length;
  uint32_t kind;
  uint64_t so;
  short type;
  uint32_t options;
  short linger;
  short state;
  uint64_t pcb;
  int protocol;
  int family;
  short qlen;
  short incqlen;
  short qlimit;
  short timeo;
  unsigned short error;
  pid_t pgid;
  uint32_t oobmark;
  uid_t uid;
};
#pragma pack(pop)

_Static_assert(offsetof(struct pcb_record, foreign) == 48, "xinpcb_n's foreign address is at 48");
_Static_assert(offsetof(struct pcb_record, local) == 64, "xinpcb_n's local address is at 64");
_Static_assert(offsetof(struct socket_record, uid) == 64, "xsocket_n's so_uid is at 64");

#define PCB_KIND 0x010
#define SOCKET_KIND 0x001
#define PCB_IPV4 0x1

/* A control block's address as 16 bytes: an IPv4 one is the last 4 of
 * its 16, mapped as [`address_bytes`] maps one. */
static void pcb_address (const uint32_t held[4], unsigned char vflag, unsigned char out[16]) {
  if ((vflag & PCB_IPV4) != 0) {
    memset(out, 0, 16);
    out[10] = 0xff;
    out[11] = 0xff;
    memcpy(out + 12, &held[3], 4);
  } else {
    memcpy(out, held, 16);
  }
}

/* The owner of the TCP socket whose own end is `there` and whose far end
 * is `here`, from the kernel's list of them, as netstat reads it. */
static int pcb_owner (const unsigned char there[16], uint16_t there_port, const unsigned char here[16],
                      uint16_t here_port, uid_t *uid) {
  size_t size = 0;
  char *list = NULL;
  /* The list grows between asking its size and reading it: ask again. */
  for (int tries = 0; tries < 4; tries++) {
    if (sysctlbyname("net.inet.tcp.pcblist_n", NULL, &size, NULL, 0) != 0) return errno;
    size += size / 4 + 4096;
    char *grown = cosmic_realloc(list, size);
    if (grown == NULL) {
      cosmic_free(list);
      return ENOMEM;
    }
    list = grown;
    if (sysctlbyname("net.inet.tcp.pcblist_n", list, &size, NULL, 0) == 0) break;
    if (errno != ENOMEM || tries == 3) {
      int failed = errno;
      cosmic_free(list);
      return failed;
    }
  }
  int found = ESRCH;
  bool matched = false;
  size_t at = 0;
  if (size >= sizeof(uint32_t)) {
    uint32_t first = 0;
    memcpy(&first, list, sizeof first);
    at = first;
  }
  while (at + 2 * sizeof(uint32_t) <= size) {
    uint32_t length = 0, kind = 0;
    memcpy(&length, list + at, sizeof length);
    memcpy(&kind, list + at + sizeof length, sizeof kind);
    if (length < 2 * sizeof(uint32_t) || length > size - at) break;
    if (kind == PCB_KIND && length >= sizeof(struct pcb_record)) {
      struct pcb_record pcb;
      memcpy(&pcb, list + at, sizeof pcb);
      unsigned char local[16], foreign[16];
      pcb_address(pcb.local, pcb.vflag, local);
      pcb_address(pcb.foreign, pcb.vflag, foreign);
      matched = pcb.local_port == there_port && pcb.foreign_port == here_port &&
        memcmp(local, there, 16) == 0 && memcmp(foreign, here, 16) == 0;
    } else if (kind == SOCKET_KIND && matched && length >= sizeof(struct socket_record)) {
      struct socket_record socket_record;
      memcpy(&socket_record, list + at, sizeof socket_record);
      /* A control block with no socket (TIME_WAIT) is listed with its
       * socket's record zeroed: its owner 0 is no owner. */
      if (socket_record.so != 0) {
        *uid = socket_record.uid;
        found = 0;
        break;
      }
      matched = false;
    } else {
      /* The socket comes right after its control block. */
      matched = false;
    }
    /* Each record is padded to 8 bytes. */
    at += ((size_t)length + 7) & ~(size_t)7;
  }
  cosmic_free(list);
  return found;
}
#endif

/* The owner of the other end of the connected stream socket `fd`: the
 * peer's credentials over a unix socket; over TCP, the owner of the
 * socket of this host whose ends are this one's, reversed. 0 and `*uid`
 * set, or why not. `dialed` says that `fd` made the connection. */
static int peer_owner (int fd, bool dialed, uid_t *uid) {
  struct sockaddr_storage here, there;
  socklen_t here_size = sizeof here, there_size = sizeof there;
  memset(&here, 0, sizeof here);
  memset(&there, 0, sizeof there);
  if (getsockname(fd, (struct sockaddr *)&here, &here_size) != 0) return errno;
  if (here.ss_family == AF_UNIX) {
#if defined(__linux__)
    struct ucred credentials;
    socklen_t size = sizeof credentials;
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) != 0) return errno;
    *uid = credentials.uid;
    return 0;
#else
    gid_t group;
    if (getpeereid(fd, uid, &group) != 0) return errno;
    return 0;
#endif
  }
  if (here.ss_family != AF_INET && here.ss_family != AF_INET6) return EAFNOSUPPORT;
  if (getpeername(fd, (struct sockaddr *)&there, &there_size) != 0) return errno;
  unsigned char here_bytes[16], there_bytes[16];
  address_bytes(&here, here_bytes);
  address_bytes(&there, there_bytes);
#if defined(__linux__)
  return proc_peer(there_bytes, address_port(&there), here_bytes, address_port(&here), dialed, uid);
#elif defined(__APPLE__)
  (void)dialed;
  return pcb_owner(there_bytes, address_port(&there), here_bytes, address_port(&here), uid);
#else
  (void)dialed;
  return ENOSYS;
#endif
}

COSMIC_SYSCALL(peer_user, 2) {
  uid_t uid = 0;
  int failure = peer_owner(cosmic_checkfd(L, 1), lua_toboolean(L, 2), &uid);
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushinteger(L, (lua_Integer)uid);
  return 1;
}

/* Linux says a peer's end (FIN) as POLLRDHUP, and POLLHUP once both
 * directions are shut or the connection is reset; Darwin says the end
 * as POLLHUP, and has no POLLRDHUP. Either sees it behind bytes still
 * unread, which a TLS close_notify always is. Both say it too for this
 * side's own shutdown of reading. */
#if defined(POLLRDHUP)
#define PEER_ENDED (POLLHUP | POLLERR | POLLRDHUP)
#else
#define PEER_ENDED (POLLHUP | POLLERR)
#endif

/* Whether the stream socket `fd` has a peer still there: true unless
 * it is plainly alive, so a descriptor that is no stream socket, or a
 * poll that fails, says gone. */
static bool peer_gone (int fd) {
  int type = 0;
  socklen_t size = sizeof type;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0 || type != SOCK_STREAM) return true;
  struct pollfd watched = { fd, POLLIN | PEER_ENDED, 0 };
  int found;
  do {
    found = poll(&watched, 1, 0);
  } while (found < 0 && errno == EINTR);
  if (found < 0 || (watched.revents & (POLLNVAL | PEER_ENDED)) != 0) return true;
  if ((watched.revents & POLLIN) == 0) return false;
  /* An end or a reset that came after the poll, or a failure Darwin
   * says only to a read: an end with nothing before it reads as 0
   * bytes, and a peek takes nothing. */
  char byte;
  ssize_t peeked;
  do {
    peeked = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
  } while (peeked < 0 && errno == EINTR);
  if (peeked > 0) return false;
  return peeked == 0 || (errno != EAGAIN && errno != EWOULDBLOCK);
}

COSMIC_SYSCALL(peer_gone, 1) {
  lua_pushboolean(L, peer_gone(cosmic_checkfd(L, 1)));
  return 1;
}

/* Asks the system to hand each datagram `fd` receives with the hops it
 * arrived with: the IPv4 TTL (IP_RECVTTL) or the IPv6 hop limit
 * (IPV6_RECVHOPLIMIT). An IPv6 socket asks for the TTL too, for an IPv4
 * datagram it receives as a mapped address, where the system allows it.
 * 0 or the errno. */
static int hops_asked (int fd, int family) {
  int on = 1;
  if (family == AF_INET) {
    return setsockopt(fd, IPPROTO_IP, IP_RECVTTL, &on, sizeof on) == 0 ? 0 : errno;
  }
  if (setsockopt(fd, IPPROTO_IPV6, IPV6_RECVHOPLIMIT, &on, sizeof on) != 0) return errno;
  (void)setsockopt(fd, IPPROTO_IP, IP_RECVTTL, &on, sizeof on);
  return 0;
}

/* The hops the datagram `message` holds the control data of arrived
 * with, from 0 to 255, or -1 where the system gave none (or cut the
 * control data short). Linux gives the TTL as an int (IP_TTL), Darwin as
 * a byte (IP_RECVTTL); both give the hop limit as an int. */
static int hops_received (struct msghdr *message, const unsigned char *control, size_t capacity) {
  if ((message->msg_flags & MSG_CTRUNC) != 0) return -1;
  /* Walked by hand, as musl's CMSG_NXTHDR compares a signed length
   * with an unsigned one. */
  size_t filled = (size_t)message->msg_controllen;
  if (filled > capacity) filled = capacity;
  size_t offset = 0;
  while (filled - offset >= sizeof(struct cmsghdr)) {
    const struct cmsghdr *part = (const struct cmsghdr *)(const void *)(control + offset);
    size_t remaining = filled - offset;
    size_t length = (size_t)part->cmsg_len;
    if (length < (size_t)CMSG_LEN(0) || length > remaining) return -1;
#if defined(__APPLE__)
    bool ttl = part->cmsg_level == IPPROTO_IP && part->cmsg_type == IP_RECVTTL;
#else
    bool ttl = part->cmsg_level == IPPROTO_IP && part->cmsg_type == IP_TTL;
#endif
    bool limit = part->cmsg_level == IPPROTO_IPV6 && part->cmsg_type == IPV6_HOPLIMIT;
    if (ttl || limit) {
      int value = -1;
      const unsigned char *data = (const unsigned char *)CMSG_DATA(part);
      if (length == (size_t)CMSG_LEN(sizeof(int))) {
        memcpy(&value, data, sizeof value);
      } else if (length == (size_t)CMSG_LEN(1)) {
        value = data[0];
      }
      return value >= 0 && value <= 255 ? value : -1;
    }
    size_t next = (size_t)CMSG_SPACE(length - (size_t)CMSG_LEN(0));
    if (next > remaining) break;
    offset += next;
  }
  return -1;
}

COSMIC_SYSCALL(datagram, 1) {
  struct target target;
  int failure = datagram_address_of(L, 1, &target);
  if (failure != 0) return cosmic_fail(L, failure);
  bool shared = lua_toboolean(L, 2);
  struct owned *owned = owner_push(L, 0);
  owned->fd = new_socket(target.address.ss_family, SOCK_DGRAM);
  if (owned->fd < 0) return cosmic_fail(L, errno);
  int on = 1;
  if (shared && setsockopt(owned->fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on) != 0) failure = errno;
#if defined(__APPLE__)
  /* Darwin lets a second socket bind an address and port only where both
   * set SO_REUSEPORT; Linux does under SO_REUSEADDR, and its SO_REUSEPORT
   * would spread unicast datagrams over the sockets besides. */
  if (shared && failure == 0 && setsockopt(owned->fd, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on) != 0) {
    failure = errno;
  }
#endif
#if defined(IP_MULTICAST_ALL)
  /* Linux hands a socket the datagrams of every group any socket of the
   * host joined, where they match its address and port, unless it is told
   * to deliver a group to its members alone, as Darwin does. */
  int all = 0;
  if (failure == 0 && target.address.ss_family == AF_INET &&
      setsockopt(owned->fd, IPPROTO_IP, IP_MULTICAST_ALL, &all, sizeof all) != 0) {
    failure = errno;
  }
#if defined(IPV6_MULTICAST_ALL)
  /* Linux before 4.20 has no such option for IPv6, and a socket there is
   * bound all the same. */
  if (target.address.ss_family == AF_INET6) {
    (void)setsockopt(owned->fd, IPPROTO_IPV6, IPV6_MULTICAST_ALL, &all, sizeof all);
  }
#endif
#endif
  if (failure == 0) failure = hops_asked(owned->fd, target.address.ss_family);
  if (failure == 0 && bind(owned->fd, (const struct sockaddr *)&target.address, target.length) != 0) {
    failure = errno;
  }
  if (failure != 0) {
    released(owned);
    return cosmic_fail(L, failure);
  }
  return 1;
}

/* Refuses a stream descriptor: its byte stream must never be read or
 * written as if it carried datagram boundaries. */
static int datagram_type (int fd) {
  int type = 0;
  socklen_t size = sizeof type;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0) return errno;
  return type == SOCK_DGRAM ? 0 : EPROTOTYPE;
}

COSMIC_SYSCALL(sendto, 3) {
  int fd = cosmic_checkfd(L, 1);
  size_t size = 0;
  const char *data = luaL_checklstring(L, 2, &size);
  luaL_argcheck(L, size <= 65535, 2, "datagram must be at most 65535 bytes");
  struct target target;
  int failure = datagram_address_of(L, 3, &target);
  if (failure == 0) failure = datagram_type(fd);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  ssize_t sent;
  do {
    sent = sendto(fd, data, size, 0, (const struct sockaddr *)&target.address, target.length);
  } while (sent < 0 && errno == EINTR);
  if (sent < 0) return cosmic_fail_effect(L, errno);
  if ((size_t)sent != size) return cosmic_fail_effect(L, EIO);
  return cosmic_ok(L);
}

/* Fills the plain Packet table at index `at` with a datagram, its hops
 * and its sender, reusing its address table where it holds one, so a
 * reader of many datagrams makes no table for each. Every string and
 * table is made before the first field is written, so a refused
 * allocation leaves the packet as it was. */
static int packet_filled (lua_State *L, int at, const char *data, size_t length, int hops,
                          const struct sockaddr_storage *address) {
  char host[INET6_ADDRSTRLEN];
  int port = 0;
  int failure = address_named(address, host, &port);
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushlstring(L, data, length);
  lua_pushstring(L, host);
  bool fresh = lua_getfield(L, at, "address") != LUA_TTABLE;
  if (fresh) {
    lua_pop(L, 1);
    lua_createtable(L, 0, 3);
  }
  /* Stack: data, host, address. */
  lua_pushliteral(L, "udp");
  lua_setfield(L, -2, "kind");
  lua_pushvalue(L, -2);
  lua_setfield(L, -2, "host");
  lua_pushinteger(L, port);
  lua_setfield(L, -2, "port");
  if (fresh) lua_setfield(L, at, "address");
  else lua_pop(L, 1);
  lua_pop(L, 1);
  lua_setfield(L, at, "data");
  if (hops >= 0) {
    lua_pushinteger(L, hops);
  } else {
    lua_pushnil(L);
  }
  lua_setfield(L, at, "hops");
  lua_pushvalue(L, at);
  return 1;
}

COSMIC_SYSCALL(recvfrom, 3) {
  int fd = cosmic_checkfd(L, 1);
  int maximum = cosmic_checkint(L, 2);
  bool reused = !lua_isnoneornil(L, 3);
  if (reused) luaL_checktype(L, 3, LUA_TTABLE);
  luaL_argcheck(L, maximum >= 1 && maximum <= 65535, 2, "max_bytes must be from 1 to 65535");
  int failure = datagram_type(fd);
  if (failure != 0) return cosmic_fail(L, failure);
  /* A fixed bounded stack buffer holds no heap resource across the Lua
   * allocations that build the result. MSG_TRUNC refuses cut packets. */
  char data[65535];
  struct sockaddr_storage address;
  memset(&address, 0, sizeof address);
  struct iovec part = { data, (size_t)maximum };
  union {
    struct cmsghdr align;
    char bytes[CMSG_SPACE(sizeof(int)) * 2];
  } control;
  memset(&control, 0, sizeof control);
  struct msghdr message;
  memset(&message, 0, sizeof message);
  message.msg_name = &address;
  message.msg_namelen = sizeof address;
  message.msg_iov = &part;
  message.msg_iovlen = 1;
  message.msg_control = control.bytes;
  message.msg_controllen = sizeof control.bytes;
  ssize_t received;
  do {
    received = recvmsg(fd, &message, 0);
  } while (received < 0 && errno == EINTR);
  if (received < 0) return cosmic_fail(L, errno);
  if ((message.msg_flags & MSG_TRUNC) != 0 || received > maximum) return cosmic_fail(L, EMSGSIZE);
  int hops = hops_received(&message, (const unsigned char *)control.bytes, sizeof control.bytes);
  if (reused) return packet_filled(L, 3, data, (size_t)received, hops, &address);
  lua_createtable(L, 0, 3);
  lua_pushlstring(L, data, (size_t)received);
  lua_setfield(L, -2, "data");
  if (hops >= 0) {
    lua_pushinteger(L, hops);
    lua_setfield(L, -2, "hops");
  }
  if (tcp_pushed(L, &address, "udp") != 1) return 3;
  lua_setfield(L, -2, "address");
  return 1;
}

/* The IPv4 address of the interface argument `arg` names, in `*out`: 0,
 * or EINVAL for a string that is no numeric IPv4 address. Nil is
 * INADDR_ANY, the interface the system chooses. Anything else raises. */
static int interface_address (lua_State *L, int arg, struct in_addr *out) {
  out->s_addr = htonl(INADDR_ANY);
  if (lua_isnoneornil(L, arg)) return 0;
  luaL_argcheck(L, lua_type(L, arg) == LUA_TSTRING, arg,
    "an IPv4 interface is named by one of its numeric addresses");
  size_t size = 0;
  const char *host = lua_tolstring(L, arg, &size);
  int family = 0;
  unsigned char raw[sizeof (struct in6_addr)];
  if (!numeric_literal(host, size, &family, raw) || family != AF_INET) return EINVAL;
  memcpy(out, raw, sizeof *out);
  return 0;
}

/* The index of the interface argument `arg` names, for IPv6: nil is 0,
 * the interface the system chooses. Anything but a whole number an
 * index can be raises. */
static unsigned interface_index (lua_State *L, int arg) {
  if (lua_isnoneornil(L, arg)) return 0;
  luaL_argcheck(L, lua_isinteger(L, arg), arg, "an IPv6 interface is named by its index");
  lua_Integer index = lua_tointeger(L, arg);
  luaL_argcheck(L, index >= 0 && index <= INT_MAX, arg, "an interface index is from 0");
  return (unsigned)index;
}

/* The family, AF_INET or AF_INET6, of the datagram socket `fd` in
 * `*family`: 0, or why it has none (EPROTOTYPE for a stream,
 * EAFNOSUPPORT for a socket of another family). */
static int multicast_family (int fd, int *family) {
  int failure = datagram_type(fd);
  if (failure != 0) return failure;
  struct sockaddr_storage address;
  socklen_t length = sizeof address;
  memset(&address, 0, sizeof address);
  if (getsockname(fd, (struct sockaddr *)&address, &length) != 0) return errno;
  if (address.ss_family != AF_INET && address.ss_family != AF_INET6) return EAFNOSUPPORT;
  *family = address.ss_family;
  return 0;
}

COSMIC_SYSCALL(membership, 4) {
  int fd = cosmic_checkfd(L, 1);
  size_t size = 0;
  const char *group = luaL_checklstring(L, 2, &size);
  bool joining = lua_toboolean(L, 4);
  int family = 0;
  unsigned char raw[sizeof (struct in6_addr)];
  int failure = datagram_type(fd);
  if (failure == 0 && !numeric_literal(group, size, &family, raw)) failure = EINVAL;
  if (failure != 0) return cosmic_fail_effect(L, failure);
  int done;
  if (family == AF_INET) {
    struct ip_mreq request;
    memset(&request, 0, sizeof request);
    memcpy(&request.imr_multiaddr, raw, sizeof request.imr_multiaddr);
    failure = interface_address(L, 3, &request.imr_interface);
    if (failure != 0) return cosmic_fail_effect(L, failure);
    done = setsockopt(fd, IPPROTO_IP, joining ? IP_ADD_MEMBERSHIP : IP_DROP_MEMBERSHIP, &request, sizeof request);
  } else {
    struct ipv6_mreq request;
    memset(&request, 0, sizeof request);
    memcpy(&request.ipv6mr_multiaddr, raw, sizeof request.ipv6mr_multiaddr);
    request.ipv6mr_interface = interface_index(L, 3);
    done = setsockopt(fd, IPPROTO_IPV6, joining ? IPV6_JOIN_GROUP : IPV6_LEAVE_GROUP, &request, sizeof request);
  }
  if (done != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(multicast_interface, 2) {
  int fd = cosmic_checkfd(L, 1);
  int family = 0;
  int failure = multicast_family(fd, &family);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  int done;
  if (family == AF_INET) {
    struct in_addr address;
    failure = interface_address(L, 2, &address);
    if (failure != 0) return cosmic_fail_effect(L, failure);
    done = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &address, sizeof address);
  } else {
    unsigned index = interface_index(L, 2);
    done = setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_IF, &index, sizeof index);
  }
  if (done != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(multicast_hops, 2) {
  int fd = cosmic_checkfd(L, 1);
  int hops = cosmic_checkint(L, 2);
  luaL_argcheck(L, hops >= 0 && hops <= 255, 2, "hops must be from 0 to 255");
  int family = 0;
  int failure = multicast_family(fd, &family);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  int done;
  if (family == AF_INET) {
    /* Darwin takes IPv4's two multicast options as one byte alone; Linux
     * takes a byte or an int. */
    unsigned char ttl = (unsigned char)hops;
    done = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof ttl);
  } else {
    done = setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, sizeof hops);
  }
  if (done != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(multicast_loop, 2) {
  int fd = cosmic_checkfd(L, 1);
  bool heard = lua_toboolean(L, 2);
  int family = 0;
  int failure = multicast_family(fd, &family);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  int done;
  if (family == AF_INET) {
    unsigned char on = heard ? 1 : 0;
    done = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &on, sizeof on);
  } else {
    unsigned on = heard ? 1 : 0;
    done = setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, &on, sizeof on);
  }
  if (done != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(multicast_settings, 1) {
  int fd = cosmic_checkfd(L, 1);
  int family = 0;
  int failure = multicast_family(fd, &family);
  if (failure != 0) return cosmic_fail(L, failure);
  lua_Integer hops;
  bool heard;
  if (family == AF_INET) {
    unsigned char ttl = 0;
    unsigned char on = 0;
    struct in_addr address;
    char text[INET_ADDRSTRLEN];
    socklen_t size = sizeof ttl;
    if (getsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, &size) != 0) return cosmic_fail(L, errno);
    size = sizeof on;
    if (getsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &on, &size) != 0) return cosmic_fail(L, errno);
    size = sizeof address;
    if (getsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &address, &size) != 0) return cosmic_fail(L, errno);
    if (inet_ntop(AF_INET, &address, text, sizeof text) == NULL) return cosmic_fail(L, errno);
    hops = ttl;
    heard = on != 0;
    lua_createtable(L, 0, 3);
    lua_pushstring(L, text);
  } else {
    int limit = 0;
    unsigned on = 0;
    unsigned index = 0;
    socklen_t size = sizeof limit;
    if (getsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &limit, &size) != 0) return cosmic_fail(L, errno);
    size = sizeof on;
    if (getsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, &on, &size) != 0) return cosmic_fail(L, errno);
    size = sizeof index;
    if (getsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_IF, &index, &size) != 0) return cosmic_fail(L, errno);
    hops = limit;
    heard = on != 0;
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, (lua_Integer)index);
  }
  lua_setfield(L, -2, "interface");
  lua_pushinteger(L, hops);
  lua_setfield(L, -2, "hops");
  lua_pushboolean(L, heard);
  lua_setfield(L, -2, "loop");
  return 1;
}

static void interfaces_release (void *resource) {
  freeifaddrs(resource);
}

/* The index of the interface `name` of `list`, 0 where the system names
 * none. Linux reads it from the interface's link-layer entry: its
 * if_nametoindex is an ioctl, which a sandboxed process's filter refuses.
 * A link with no hardware address (a tun device such as tailscale0 or a
 * WireGuard interface, ARPHRD_NONE) has no link-layer address in its
 * entry, since musl's getifaddrs gives one only from an IFLA_ADDRESS of at
 * most 24 bytes, so its index is
 * asked of the kernel by name over a NETLINK_ROUTE socket, which the
 * filter lets through wherever it lets getifaddrs's own through. An
 * address's entry may be named by its label, the interface's name and
 * then ":" and an alias ("eth0:1"), which is the interface's all the same. */
static lua_Integer interface_named (const struct ifaddrs *list, const char *name) {
#if defined(__linux__)
  size_t size = strcspn(name, ":");
  for (const struct ifaddrs *entry = list; entry != NULL; entry = entry->ifa_next) {
    if (entry->ifa_addr != NULL && entry->ifa_addr->sa_family == AF_PACKET &&
        strncmp(entry->ifa_name, name, size) == 0 && entry->ifa_name[size] == '\0') {
      return ((const struct sockaddr_ll *)entry->ifa_addr)->sll_ifindex;
    }
  }
  /* TODO: give this a test that reaches it on every Linux leg, once a
   * test's sandbox can make a link with no hardware address (a tun device):
   * CI's links all have one, so only a host with such a link (tailscale0)
   * enters it, through cosmic/net_multicast_test.tl. */
  if (size >= IFNAMSIZ) return 0;
  struct {
    struct nlmsghdr header;
    struct ifinfomsg link;
    char attribute[RTA_SPACE(IFNAMSIZ)];
  } request;
  memset(&request, 0, sizeof request);
  struct rtattr *named = (struct rtattr *)request.attribute;
  named->rta_type = IFLA_IFNAME;
  named->rta_len = (unsigned short)RTA_LENGTH(size + 1);
  memcpy(RTA_DATA(named), name, size);
  request.header.nlmsg_len = NLMSG_LENGTH(sizeof request.link) + RTA_ALIGN(named->rta_len);
  request.header.nlmsg_type = RTM_GETLINK;
  request.header.nlmsg_flags = NLM_F_REQUEST;
  request.link.ifi_family = AF_UNSPEC;
  int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
  if (fd < 0) return 0;
  /* What the kernel sends back is one RTM_NEWLINK, or an NLMSG_ERROR
   * where no link has the name; only its header and ifinfomsg are read,
   * and the attributes after them are cut off. The kernel queues it
   * before send returns, so the receive does not wait for one that is not
   * there. */
  union {
    struct nlmsghdr header;
    char bytes[NLMSG_SPACE(sizeof(struct ifinfomsg))];
  } reply;
  ssize_t got = -1;
  if (send(fd, &request, request.header.nlmsg_len, 0) == (ssize_t)request.header.nlmsg_len) {
    do {
      got = recv(fd, &reply, sizeof reply, MSG_DONTWAIT);
    } while (got < 0 && errno == EINTR);
  }
  close(fd);
  if (got < (ssize_t)NLMSG_LENGTH(sizeof(struct ifinfomsg)) || reply.header.nlmsg_type != RTM_NEWLINK)
    return 0;
  return ((const struct ifinfomsg *)NLMSG_DATA(&reply.header))->ifi_index;
#else
  (void)list;
  return (lua_Integer)if_nametoindex(name);
#endif
}

COSMIC_SYSCALL(interfaces, 0) {
  struct cosmic_guard *guard = cosmic_guard_push(L, interfaces_release);
  struct ifaddrs *list = NULL;
  if (getifaddrs(&list) != 0) return cosmic_fail(L, errno);
  guard->resource = list;
  lua_newtable(L);
  lua_Integer count = 0;
  for (struct ifaddrs *entry = list; entry != NULL; entry = entry->ifa_next) {
    lua_createtable(L, 0, 7);
    lua_pushstring(L, entry->ifa_name);
    lua_setfield(L, -2, "name");
    lua_pushinteger(L, interface_named(list, entry->ifa_name));
    lua_setfield(L, -2, "index");
    lua_pushboolean(L, (entry->ifa_flags & IFF_UP) != 0);
    lua_setfield(L, -2, "up");
    lua_pushboolean(L, (entry->ifa_flags & IFF_LOOPBACK) != 0);
    lua_setfield(L, -2, "loopback");
    lua_pushboolean(L, (entry->ifa_flags & IFF_MULTICAST) != 0);
    lua_setfield(L, -2, "multicast");
    int family = entry->ifa_addr == NULL ? AF_UNSPEC : entry->ifa_addr->sa_family;
    char text[INET6_ADDRSTRLEN];
    const char *named = NULL;
    if (family == AF_INET) {
      named = inet_ntop(AF_INET, &((const struct sockaddr_in *)entry->ifa_addr)->sin_addr, text, sizeof text);
    } else if (family == AF_INET6) {
      struct in6_addr address = ((const struct sockaddr_in6 *)entry->ifa_addr)->sin6_addr;
#if defined(__APPLE__)
      /* Darwin's kernel keeps a link-local address's interface index in
       * its second group (KAME's embedded scope); the address itself has
       * zeros there. */
      if (IN6_IS_ADDR_LINKLOCAL(&address)) {
        address.s6_addr[2] = 0;
        address.s6_addr[3] = 0;
      }
#endif
      named = inet_ntop(AF_INET6, &address, text, sizeof text);
    }
    if (named != NULL) {
      lua_pushstring(L, family == AF_INET ? "ipv4" : "ipv6");
      lua_setfield(L, -2, "family");
      lua_pushstring(L, text);
      lua_setfield(L, -2, "address");
    }
    lua_rawseti(L, -2, ++count);
  }
  return 1;
}

COSMIC_SYSCALL(send, 4) {
  int fd = cosmic_checkfd(L, 1);
  size_t size;
  const char *data = luaL_checklstring(L, 2, &size);
  lua_Integer from = luaL_optinteger(L, 3, 1);
  luaL_argcheck(L, from >= 1 && (lua_Unsigned)from - 1 <= size, 3, "out of range");
  lua_Integer to = luaL_optinteger(L, 4, (lua_Integer)size);
  luaL_argcheck(L, to >= from - 1 && (lua_Unsigned)to <= size, 4, "out of range");
  data += from - 1;
  size = (size_t)(to - (from - 1));
#if defined(MSG_NOSIGNAL)
  const int flags = MSG_NOSIGNAL | MSG_DONTWAIT;
#else
  const int flags = MSG_DONTWAIT;
#endif
  ssize_t sent;
  do {
    sent = send(fd, data, size, flags);
  } while (sent < 0 && errno == EINTR);
  if (sent < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, (lua_Integer)sent);
  return 1;
}

/* Descriptor batches use one marker byte, not a stream framing protocol:
 * callers keep this channel solely for descriptor passing. The bound
 * limits both native ancillary storage and the owners prepared before
 * recvmsg can hand descriptors to the process. */
#define RIGHTS_MAX 16
#if defined(__APPLE__)
/* XNU installs every right before copyout_control truncates the control
 * buffer, so a short receive buffer leaks unseen descriptors. Receive
 * the complete kernel bound, not the caller's expected count. XNU's
 * sockargs limits MT_CONTROL to MCLBYTES (2048); unp_internalize requires
 * exactly one SCM_RIGHTS header spanning that mbuf. Its UIPC_MAX_CMSG_FD
 * is 512 (also statically checked against MCLBYTES / sizeof(int)).
 * sbappendcontrol_internal keeps each send in its own record and
 * soreceive_ctl externalizes only the first record. Neither RLIMIT nor
 * a stream of control-only sends can raise the per-receive bound.
 * See apple-oss-distributions/xnu bsd/kern/uipc_{syscalls,usrreq,socket,
 * socket2}.c and bsd/arm/param.h: xnu-11417.101.15 (macOS 15),
 * xnu-7195.50.7.100.1 (macOS 11), and current XNU. */
#define RIGHTS_RECEIVE_MAX 512
#else
/* Linux closes omitted rights itself; keep truncation exercised there. */
#define RIGHTS_RECEIVE_MAX RIGHTS_MAX
#endif

/* Refuses the runtime's retained artifact even under another descriptor
 * number: SCM_RIGHTS duplicates a descriptor, so checking only the
 * retained number would hand every carried module past a sealed store.
 * Runtime failures, an already closed descriptor included, keep errno's
 * value shape rather than raising. */
static int rights_checked (lua_State *L, int arg, int fd) {
  cosmic_argfd(L, arg, fd);
  struct stat sent;
  if (fstat(fd, &sent) != 0) return errno;
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  if (artifact != NULL) {
    struct stat retained;
    if (fstat(artifact->fd, &retained) != 0) return errno;
    luaL_argcheck(L, sent.st_dev != retained.st_dev || sent.st_ino != retained.st_ino,
                  arg, "is an alias of this program's retained artifact descriptor");
  }
  return 0;
}

/* An ancillary channel must be a Unix stream socket. Passing rights
 * on other transports is never silently treated as an ordinary send. */
static int rights_channel (int fd) {
  struct sockaddr_storage address = {0};
  socklen_t length = sizeof address;
  if (getsockname(fd, (struct sockaddr *)&address, &length) != 0) return errno;
  if (address.ss_family != AF_UNIX) return EAFNOSUPPORT;
  int kind = 0;
  length = sizeof kind;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &kind, &length) != 0) return errno;
  return kind == SOCK_STREAM ? 0 : EPROTOTYPE;
}

COSMIC_SYSCALL(recv, 2) {
  int fd = cosmic_checkfd(L, 1);
  int maximum = cosmic_checkint(L, 2);
  luaL_argcheck(L, maximum >= 1 && maximum <= 65536, 2, "max_bytes must be from 1 to 65536");
  /* A fixed bounded stack buffer holds no heap resource across the Lua
   * allocation that builds the result. */
  char data[65536];
  size_t want = (size_t)maximum < sizeof data ? (size_t)maximum : sizeof data;
  ssize_t received;
  do {
    received = recv(fd, data, want, MSG_DONTWAIT);
  } while (received < 0 && errno == EINTR);
  if (received < 0) return cosmic_fail(L, errno);
  lua_pushlstring(L, data, (size_t)received);
  return 1;
}

COSMIC_SYSCALL(unix_stream, 1) {
  int fd = cosmic_checkfd(L, 1);
  int failure = rights_channel(fd);
  if (failure != 0) return cosmic_fail_effect(L, failure);
#if !defined(MSG_NOSIGNAL)
  int on = 1;
  if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) != 0)
    return cosmic_fail_effect(L, errno);
#endif
  return cosmic_ok(L);
}

COSMIC_SYSCALL(adopt_unix, 1) {
  int fd = cosmic_checkfd(L, 1);
  struct owned *owned = owner_push(L, 0);
  /* The copy is what is checked, as in adopt. */
  owned->fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
  if (owned->fd < 0) return cosmic_fail(L, errno);
  int failure = rights_channel(owned->fd);
  if (failure == 0) {
    int flags = fcntl(owned->fd, F_GETFL);
    if (flags < 0 || fcntl(owned->fd, F_SETFL, flags | O_NONBLOCK) != 0) failure = errno;
  }
#if !defined(MSG_NOSIGNAL)
  if (failure == 0) {
    int on = 1;
    if (setsockopt(owned->fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) != 0) failure = errno;
  }
#endif
  if (failure != 0) {
    released(owned);
    return cosmic_fail(L, failure);
  }
  return 1;
}

int cosmic_send_rights (int channel, const int *fds, size_t count, void *room) {
  memset(room, 0, CMSG_SPACE(count * sizeof(int)));
  char marker = '\0';
  struct iovec payload = { &marker, 1 };
  struct msghdr message;
  memset(&message, 0, sizeof message);
  message.msg_iov = &payload;
  message.msg_iovlen = 1;
  message.msg_control = room;
  message.msg_controllen = (socklen_t)CMSG_SPACE(count * sizeof(int));
  struct cmsghdr *rights = CMSG_FIRSTHDR(&message);
  rights->cmsg_level = SOL_SOCKET;
  rights->cmsg_type = SCM_RIGHTS;
  rights->cmsg_len = (socklen_t)CMSG_LEN(count * sizeof(int));
  memcpy(CMSG_DATA(rights), fds, count * sizeof(int));
#if defined(MSG_NOSIGNAL)
  const int flags = MSG_NOSIGNAL;
#else
  /* Received or inherited channels need not have been made here, so
   * macOS cannot rely on stream_socket having suppressed SIGPIPE. */
  int on = 1;
  if (setsockopt(channel, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) != 0) return errno;
  const int flags = 0;
#endif
  ssize_t sent;
  do {
    sent = sendmsg(channel, &message, flags);
  } while (sent < 0 && errno == EINTR);
  if (sent < 0) return errno;
  return sent == 1 ? 0 : EPROTO;
}

COSMIC_SYSCALL(sendfds, 2) {
  int fd = cosmic_checkfd(L, 1);
  luaL_checktype(L, 2, LUA_TTABLE);
  size_t count = lua_rawlen(L, 2);
  luaL_argcheck(L, count >= 1 && count <= RIGHTS_MAX, 2, "expected 1 to 16 descriptors");
  int descriptors[RIGHTS_MAX];
  for (size_t i = 0; i < count; i++) {
    lua_rawgeti(L, 2, (lua_Integer)i + 1);
    descriptors[i] = cosmic_checkfd(L, -1);
    int failure = rights_checked(L, 2, descriptors[i]);
    lua_pop(L, 1);
    if (failure != 0) return cosmic_fail_effect(L, failure);
  }
  int failure = rights_channel(fd);
  COSMIC_RIGHTS_ROOM(RIGHTS_MAX) room;
  if (failure == 0) failure = cosmic_send_rights(fd, descriptors, count, &room);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
}

/* The guard owns every descriptor recvmsg installs, including extras a
 * rejected frame delivered, until each has been handed to its owner.
 * The block is native heap rather than a C local: a close refused for
 * lack of memory may leave its release to the collector. */
struct received_rights {
  size_t count;
  int descriptors[RIGHTS_RECEIVE_MAX];
};

static void rights_release (void *resource) {
  struct received_rights *received = resource;
  for (size_t i = 0; i < received->count; i++) {
    if (received->descriptors[i] >= 0) close(received->descriptors[i]);
  }
  cosmic_free(received);
}

COSMIC_SYSCALL(recvfds, 2) {
  int fd = cosmic_checkfd(L, 1);
  int count = cosmic_checkint(L, 2);
  luaL_argcheck(L, count >= 1 && count <= RIGHTS_MAX, 2, "expected 1 to 16 descriptors");
  int failure = rights_channel(fd);
  if (failure != 0) return cosmic_fail(L, failure);
  lua_createtable(L, count, 0);
  int answer = lua_gettop(L);
  struct owned *owners[RIGHTS_MAX];
  for (int i = 0; i < count; i++) {
    owners[i] = owner_push(L, 0);
    lua_rawseti(L, answer, i + 1);
  }
  struct cosmic_guard *guard = cosmic_guard_push(L, rights_release);
  struct received_rights *received = cosmic_calloc(1, sizeof *received);
  if (received == NULL) return cosmic_fail(L, ENOMEM);
  guard->resource = received;
  union {
    struct cmsghdr alignment;
    unsigned char bytes[CMSG_SPACE(RIGHTS_RECEIVE_MAX * sizeof(int))];
  } control;
  memset(&control, 0, sizeof control);
  char marker = '\1';
  struct iovec payload = { &marker, 1 };
  struct msghdr message;
  memset(&message, 0, sizeof message);
  message.msg_iov = &payload;
  message.msg_iovlen = 1;
  message.msg_control = control.bytes;
#if defined(__APPLE__)
  const socklen_t capacity = sizeof control.bytes;
#else
  const socklen_t capacity = (socklen_t)CMSG_SPACE((size_t)count * sizeof(int));
#endif
  message.msg_controllen = capacity;
#if defined(MSG_CMSG_CLOEXEC)
  const int flags = MSG_CMSG_CLOEXEC;
#else
  const int flags = 0;
#endif
  ssize_t got;
  do {
    got = recvmsg(fd, &message, flags);
  } while (got < 0 && errno == EINTR);
  if (got < 0) return cosmic_fail(L, errno);
  bool malformed = message.msg_controllen > capacity;
  if (malformed) message.msg_controllen = capacity;
  size_t offset = 0;
  while ((size_t)message.msg_controllen - offset >= sizeof(struct cmsghdr)) {
    struct cmsghdr *rights = (struct cmsghdr *)(control.bytes + offset);
    size_t remaining = (size_t)message.msg_controllen - offset;
    if (rights->cmsg_len < CMSG_LEN(0) || remaining < CMSG_LEN(0)) {
      malformed = true;
      break;
    }
    size_t bytes = rights->cmsg_len - CMSG_LEN(0);
    if (bytes > remaining - CMSG_LEN(0)) {
      /* Darwin can keep the full cmsg_len when truncating the payload.
       * The delivered prefix still owns descriptors: guard those before
       * rejecting the frame rather than abandon them with the header. */
      bytes = remaining - CMSG_LEN(0);
      malformed = true;
    }
    size_t next = CMSG_SPACE(bytes);
    if (rights->cmsg_level != SOL_SOCKET || rights->cmsg_type != SCM_RIGHTS) {
      malformed = true;
      if (next > remaining) break;
      offset += next;
      continue;
    }
    if (bytes % sizeof(int) != 0) malformed = true;
    for (size_t i = 0; i < bytes / sizeof(int); i++) {
      int descriptor;
      memcpy(&descriptor, CMSG_DATA(rights) + i * sizeof(int), sizeof descriptor);
      if (received->count < RIGHTS_RECEIVE_MAX) {
        received->descriptors[received->count++] = descriptor;
      } else {
        close(descriptor);
        malformed = true;
      }
    }
    if (next > remaining) break;
    offset += next;
  }
  if (got != 1 || marker != '\0' || malformed ||
      (message.msg_flags & (MSG_CTRUNC | MSG_TRUNC)) != 0 ||
      received->count != (size_t)count) return cosmic_fail(L, EPROTO);
  for (int i = 0; i < count; i++) {
    int descriptor = received->descriptors[i];
    failure = rights_checked(L, 1, descriptor);
    if (failure != 0) return cosmic_fail(L, failure);
    int old = fcntl(descriptor, F_GETFD);
    if (old < 0 || fcntl(descriptor, F_SETFD, old | FD_CLOEXEC) != 0)
      return cosmic_fail(L, errno);
  }
  for (int i = 0; i < count; i++) {
    owners[i]->fd = received->descriptors[i];
    received->descriptors[i] = -1;
  }
  lua_pushvalue(L, answer);
  return 1;
}

COSMIC_SYSCALL(reset_on_close, 1) {
  int fd = cosmic_checkfd(L, 1);
  struct linger abort_close = {.l_onoff = 1, .l_linger = 0};
  if (setsockopt(fd, SOL_SOCKET, SO_LINGER, &abort_close, sizeof abort_close) != 0)
    return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(keepalive, 2) {
  int fd = cosmic_checkfd(L, 1);
  lua_Integer seconds = luaL_checkinteger(L, 2);
  luaL_argcheck(L, seconds >= 0 && seconds <= COSMIC_KEEPALIVE_SECONDS_MAX, 2,
    "seconds must be from 0 to 32767");
  int failure = kept_alive(fd, (int)seconds);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(keepalive_settings, 1) {
  int fd = cosmic_checkfd(L, 1);
  int on = 0, idle = 0, interval = 0, probes = 0;
  socklen_t size = sizeof on;
  if (getsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, &size) != 0) return cosmic_fail(L, errno);
  size = sizeof idle;
  if (getsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, &size) != 0) return cosmic_fail(L, errno);
  size = sizeof interval;
  if (getsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, &size) != 0) return cosmic_fail(L, errno);
  size = sizeof probes;
  if (getsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &probes, &size) != 0) return cosmic_fail(L, errno);
  lua_createtable(L, 0, 4);
  lua_pushboolean(L, on != 0);
  lua_setfield(L, -2, "on");
  lua_pushinteger(L, idle);
  lua_setfield(L, -2, "idle");
  lua_pushinteger(L, interval);
  lua_setfield(L, -2, "interval");
  lua_pushinteger(L, probes);
  lua_setfield(L, -2, "probes");
  return 1;
}

COSMIC_SYSCALL(shutdown, 2) {
  int fd = cosmic_checkfd(L, 1);
  static const char *const names[] = {"read", "write", "both", NULL};
  static const int hows[] = {SHUT_RD, SHUT_WR, SHUT_RDWR};
  int how = hows[luaL_checkoption(L, 2, NULL, names)];
  if (shutdown(fd, how) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

/* What `resolve` returns where the resolver, not the system, refused:
 * negative, so none is an errno's number, and fixed, so every OS reads
 * the same (they are glibc's EAI_NONAME, EAI_FAIL and EAI_NODATA). */
#define RESOLVE_NOTFOUND (-2)
#define RESOLVE_FAILED (-4)
#define RESOLVE_NODATA (-5)

/* The longest a host name may be, with its trailing dot (RFC 1035). */
#define RESOLVE_NAME_MAX 254

/* Sockets c-ares may have open at once that a wait watches: a UDP and a
 * TCP socket for each of a few servers. One past it is not watched, and
 * its query ends by the retry timer or the call's deadline instead. */
#define RESOLVE_WATCHED_MAX 64

struct watched_socket {
  ares_socket_t fd;
  short events;
};

struct resolution;

/* The query of one family, A or AAAA: how it ended and what it found.
 * Each family is asked apart, so a failure of one is told from the
 * other's success rather than folded into it. */
struct family_query {
  struct resolution *resolution;
  int family;
  struct ares_addrinfo *found;
  int status;
  bool done;
};

/* The families a name lookup asks, in the order their addresses are
 * listed. */
#define RESOLVE_FAMILIES 2

/* One lookup: the channel, what each family's query found and the
 * sockets it has open. A `Lookup` userdata owns it, so a raise while
 * the result is built leaves it to the collector; the channel goes
 * first at release, as destroying it ends a query still pending, which
 * calls `resolved` (or `answered`) once more, with ARES_EDESTRUCTION, while this struct
 * is still whole. `done` once every query is. */
struct resolution {
  ares_channel_t *channel;
  struct family_query queries[RESOLVE_FAMILIES];
  bool done;
  size_t watching;
  struct watched_socket sockets[RESOLVE_WATCHED_MAX];
  /* A numeric address resolves to itself: its family (0 for a name) and
   * bytes. */
  int literal_family;
  unsigned char literal[sizeof(struct in6_addr)];
  /* A lookup of records asks one type of the name, in the first query
   * alone (0 for addresses), and keeps the response its query ended
   * with, as c-ares writes it, NULL where it ended with none. */
  int record_type;
  unsigned char *answer;
  size_t answer_size;
  /* Whether the name was asked as written alone, though it has search
   * domains to be asked under where it is not found so. */
  bool searches;
};

static void resolution_release (void *resource) {
  struct resolution *resolution = resource;
  if (resolution->channel != NULL) ares_destroy(resolution->channel);
  for (int at = 0; at < RESOLVE_FAMILIES; at++) {
    if (resolution->queries[at].found != NULL) ares_freeaddrinfo(resolution->queries[at].found);
  }
  if (resolution->answer != NULL) ares_free_string(resolution->answer);
  cosmic_free(resolution);
}

static void resolved (void *arg, int status, int timeouts, struct ares_addrinfo *found) {
  struct family_query *query = arg;
  (void)timeouts;
  if (query->done) {
    ares_freeaddrinfo(found);
    return;
  }
  query->done = true;
  query->status = status;
  query->found = found;
  struct resolution *resolution = query->resolution;
  bool every = true;
  for (int at = 0; at < RESOLVE_FAMILIES; at++) every = every && resolution->queries[at].done;
  resolution->done = every;
}

/* The end of a lookup of records: its status, and the response as
 * c-ares writes it, kept for `answer`. A response that cannot be
 * written ends it with that failure. */
static void answered (void *arg, ares_status_t status, size_t timeouts, const ares_dns_record_t *response) {
  struct family_query *query = arg;
  (void)timeouts;
  if (query->done) return;
  query->done = true;
  struct resolution *resolution = query->resolution;
  if (status == ARES_SUCCESS && response != NULL) {
    status = ares_dns_write(response, &resolution->answer, &resolution->answer_size);
    if (status != ARES_SUCCESS) resolution->answer = NULL;
  }
  query->status = (int)status;
  resolution->done = true;
}

/* c-ares's report that it opened, wants or closed a socket, kept as the
 * poll set the wait reads. */
static void socket_state (void *arg, ares_socket_t fd, int readable, int writable) {
  struct resolution *resolution = arg;
  short events = (short)((readable ? POLLIN : 0) | (writable ? POLLOUT : 0));
  for (size_t at = 0; at < resolution->watching; at++) {
    if (resolution->sockets[at].fd != fd) continue;
    if (events != 0) {
      resolution->sockets[at].events = events;
    } else {
      resolution->sockets[at] = resolution->sockets[--resolution->watching];
    }
    return;
  }
  if (events != 0 && resolution->watching < RESOLVE_WATCHED_MAX) {
    resolution->sockets[resolution->watching].fd = fd;
    resolution->sockets[resolution->watching].events = events;
    resolution->watching++;
  }
}

/* Hands c-ares what happened to `fd`: it is readable, writable, or
 * neither (ARES_SOCKET_BAD), which runs its timers. */
static void resolution_process (struct resolution *resolution, ares_socket_t fd, bool readable, bool writable) {
  ares_process_fd(resolution->channel, readable ? fd : ARES_SOCKET_BAD, writable ? fd : ARES_SOCKET_BAD);
}

/* Returns the failure of a lookup c-ares ended with `status`; `records`
 * for a lookup of records, whose name may have none of its type. */
static int resolve_failed_of (lua_State *L, int status, bool records) {
  int code;
  const char *why;
  switch (status) {
    case ARES_ENOTFOUND:
    code = RESOLVE_NOTFOUND;
    why = "name not found";
    break;
    case ARES_ENODATA:
    code = RESOLVE_NODATA;
    why = records ? "name has no record of that type" : "name has no address";
    break;
    case ARES_ETIMEOUT:
    return cosmic_fail(L, ETIMEDOUT);
    case ARES_ECONNREFUSED:
    return cosmic_fail(L, ECONNREFUSED);
    case ARES_ENOMEM:
    return cosmic_fail(L, ENOMEM);
    case ARES_EBADNAME:
    case ARES_EBADQUERY:
    case ARES_EBADFAMILY:
    return cosmic_fail(L, EINVAL);
    default:
    code = RESOLVE_FAILED;
    why = "name server failed";
    break;
  }
  lua_pushnil(L);
  lua_pushstring(L, why);
  lua_pushinteger(L, code);
  return 3;
}

/* Returns the failure of a lookup of addresses c-ares ended with
 * `status`. */
static int resolve_failed (lua_State *L, int status) {
  return resolve_failed_of(L, status, false);
}

/* Whether a family's query ended by a failure rather than an answer:
 * neither success nor "no such name" nor "no address". */
static bool lookup_failed_hard (int status) {
  return status != ARES_SUCCESS && status != ARES_ENOTFOUND && status != ARES_ENODATA;
}

/* Appends `{ address = ..., family = ... }` for the raw address at
 * `address` of `family` to the table on top, as its element `index`. */
static void resolved_pushed (lua_State *L, int family, const void *address, lua_Integer index) {
  char text[INET6_ADDRSTRLEN];
  if (inet_ntop(family, address, text, sizeof text) == NULL) text[0] = '\0';
  lua_createtable(L, 0, 2);
  lua_pushstring(L, text);
  lua_setfield(L, -2, "address");
  lua_pushstring(L, family == AF_INET ? "ipv4" : "ipv6");
  lua_setfield(L, -2, "family");
  lua_rawseti(L, -2, index);
}

/* Appends what the queries of `resolution` that are done found to the
 * empty table on top, as [`resolved_pushed`] does, and returns how
 * many. */
static lua_Integer resolved_listed (lua_State *L, const struct resolution *resolution) {
  lua_Integer count = 0;
  for (int at = 0; at < RESOLVE_FAMILIES; at++) {
    const struct family_query *query = &resolution->queries[at];
    if (!query->done || query->status != ARES_SUCCESS || query->found == NULL) continue;
    for (struct ares_addrinfo_node *node = query->found->nodes; node != NULL; node = node->ai_next) {
      if (node->ai_family == AF_INET) {
        resolved_pushed(L, AF_INET, &((struct sockaddr_in *)node->ai_addr)->sin_addr, ++count);
      } else if (node->ai_family == AF_INET6) {
        resolved_pushed(L, AF_INET6, &((struct sockaddr_in6 *)node->ai_addr)->sin6_addr, ++count);
      }
    }
  }
  return count;
}

/* Whether `name`, `size` bytes, is one `lookup` refuses before asking:
 * empty, past RESOLVE_NAME_MAX, or holding a NUL or a "%". */
static bool resolve_refused (const char *name, size_t size) {
  return size == 0 || size > RESOLVE_NAME_MAX || memchr(name, '\0', size) != NULL ||
    memchr(name, '%', size) != NULL;
}

#define LOOKUP_TYPE "cosmic.socket.lookup"

/* What a `Lookup` userdata holds: its lookup, NULL once closed. */
struct lookup {
  struct resolution *resolution;
};

static struct resolution *lookup_open (lua_State *L) {
  struct lookup *lookup = luaL_checkudata(L, 1, LOOKUP_TYPE);
  luaL_argcheck(L, lookup->resolution != NULL, 1, "the lookup is closed");
  return lookup->resolution;
}

/* The integer at element `index` of the table at `table`, which must
 * fit an int. */
static int lookup_element (lua_State *L, int table, lua_Integer index) {
  lua_rawgeti(L, table, index);
  int value = cosmic_checkint(L, lua_gettop(L));
  lua_pop(L, 1);
  return value;
}

/* Hands c-ares the readiness the caller found: `fds` and `events` are
 * parallel lists of descriptors and what each had (poll's bits). */
static void lookup_ready (lua_State *L, struct resolution *resolution, int fds, int events) {
  lua_Integer count = (lua_Integer)lua_rawlen(L, fds);
  luaL_argcheck(L, (lua_Integer)lua_rawlen(L, events) == count, events, "events must pair with fds");
  for (lua_Integer i = 1; i <= count; i++) {
    int fd = lookup_element(L, fds, i);
    int had = lookup_element(L, events, i);
    bool readable = (had & (POLLIN | POLLHUP | POLLERR)) != 0;
    bool writable = (had & POLLOUT) != 0;
    if (readable || writable) resolution_process(resolution, fd, readable, writable);
  }
}

/* How long c-ares may sleep before its timers need a call, in
 * milliseconds rounded up, -1 for no timer. */
static int lookup_timer (struct resolution *resolution) {
  struct timeval retry;
  struct timeval *soonest = ares_timeout(resolution->channel, NULL, &retry);
  if (soonest == NULL) return -1;
  int64_t ms = (int64_t)soonest->tv_sec * 1000 + (soonest->tv_usec + 999) / 1000;
  return ms > INT_MAX ? INT_MAX : (int)ms;
}

static int lookup_step (lua_State *L) {
  struct resolution *resolution = lookup_open(L);
  if (!lua_isnoneornil(L, 2) || !lua_isnoneornil(L, 3)) {
    luaL_checktype(L, 2, LUA_TTABLE);
    luaL_checktype(L, 3, LUA_TTABLE);
    lookup_ready(L, resolution, 2, 3);
  }
  resolution_process(resolution, ARES_SOCKET_BAD, false, false);
  lua_settop(L, 1);
  lua_pushboolean(L, resolution->done);
  lua_createtable(L, (int)resolution->watching, 0);
  lua_createtable(L, (int)resolution->watching, 0);
  lua_Integer watched = 0;
  for (size_t at = 0; at < resolution->watching; at++) {
    lua_pushinteger(L, resolution->sockets[at].fd);
    lua_rawseti(L, -3, ++watched);
    lua_pushinteger(L, resolution->sockets[at].events);
    lua_rawseti(L, -2, watched);
  }
  lua_pushinteger(L, resolution->done ? -1 : lookup_timer(resolution));
  return 4;
}

static int lookup_wait (lua_State *L) {
  struct resolution *resolution = lookup_open(L);
  int timeout = cosmic_checkint(L, 2);
  luaL_argcheck(L, timeout >= -1, 2, "timeout is out of range");
  int64_t deadline = cosmic_deadline_ms(timeout);
  if (resolution->done) return cosmic_ok(L);
  if (cosmic_signal_caught()) return cosmic_fail_effect(L, EINTR);
  int left = cosmic_wait_slice(deadline);
  int timer = lookup_timer(resolution);
  if (timer >= 0 && timer < left) left = timer;
  struct pollfd polled[RESOLVE_WATCHED_MAX];
  size_t count = 0;
  for (size_t at = 0; at < resolution->watching; at++) {
    polled[count].fd = resolution->sockets[at].fd;
    polled[count].events = resolution->sockets[at].events;
    polled[count].revents = 0;
    count++;
  }
  int found = poll(polled, (nfds_t)count, left);
  if (found < 0 && errno != EINTR) return cosmic_fail_effect(L, errno);
  if (found <= 0) {
    resolution_process(resolution, ARES_SOCKET_BAD, false, false);
    return cosmic_ok(L);
  }
  for (size_t at = 0; at < count; at++) {
    if (polled[at].revents == 0) continue;
    bool readable = (polled[at].revents & (POLLIN | POLLHUP | POLLERR)) != 0;
    bool writable = (polled[at].revents & POLLOUT) != 0;
    resolution_process(resolution, polled[at].fd, readable, writable);
  }
  return cosmic_ok(L);
}

static int lookup_result (lua_State *L) {
  struct resolution *resolution = lookup_open(L);
  luaL_argcheck(L, resolution->record_type == 0, 1, "a lookup of records has an answer, not addresses");
  if (resolution->literal_family != 0) {
    lua_createtable(L, 1, 0);
    resolved_pushed(L, resolution->literal_family, resolution->literal, 1);
    return 1;
  }
  if (!resolution->done) return cosmic_fail (L, ETIMEDOUT);
  /* The first family that failed other than by having no address. */
  struct family_query *failed = NULL;
  bool not_found = false;
  for (int at = 0; at < RESOLVE_FAMILIES; at++) {
    struct family_query *query = &resolution->queries[at];
    if (query->status == ARES_ENOTFOUND) not_found = true;
    if (failed == NULL && lookup_failed_hard(query->status)) failed = query;
  }
  lua_createtable(L, 4, 0);
  if (resolved_listed(L, resolution) > 0) return 1;
  lua_pop(L, 1);
  /* No address: a family's own failure says why before "no such name",
   * and that before "no address". */
  if (failed != NULL) return resolve_failed (L, failed->status);
  return resolve_failed(L, not_found ? ARES_ENOTFOUND : ARES_ENODATA);
}

/* answer: the response a lookup of records ended with, as bytes. */
static int lookup_answer (lua_State *L) {
  struct resolution *resolution = lookup_open(L);
  luaL_argcheck(L, resolution->record_type != 0, 1, "a lookup of addresses has addresses, not an answer");
  if (!resolution->done) return cosmic_fail (L, ETIMEDOUT);
  int status = resolution->queries[0].status;
  if (status != ARES_SUCCESS) return resolve_failed_of (L, status, true);
  if (resolution->answer == NULL) return resolve_failed_of (L, ARES_EBADRESP, true);
  lua_pushlstring(L, (const char *)resolution->answer, resolution->answer_size);
  return 1;
}

/* incomplete: the family, "ipv4" or "ipv6", whose query failed (other
 * than by having no such name or no address) while the other's
 * answered, then why and the code as `result` gives them; nil where
 * there is none, or the lookup is not done. */
static int lookup_incomplete (lua_State *L) {
  struct resolution *resolution = lookup_open(L);
  if (!resolution->done || resolution->literal_family != 0) {
    lua_pushnil(L);
    return 1;
  }
  struct family_query *failed = NULL;
  int failures = 0;
  for (int at = 0; at < RESOLVE_FAMILIES; at++) {
    struct family_query *query = &resolution->queries[at];
    if (!lookup_failed_hard(query->status)) continue;
    failures++;
    failed = query;
  }
  if (failures != 1 || failed->family == AF_UNSPEC) {
    lua_pushnil(L);
    return 1;
  }
  lua_pushstring(L, failed->family == AF_INET ? "ipv4" : "ipv6");
  resolve_failed(L, failed->status);
  /* resolve_failed pushed nil, why and the code: drop its nil. */
  lua_remove(L, -3);
  return 3;
}

/* partial: the addresses of the queries done so far, then whether the
 * IPv4 one is done, and the IPv6 one. */
static int lookup_partial (lua_State *L) {
  struct resolution *resolution = lookup_open(L);
  luaL_argcheck(L, resolution->record_type == 0, 1, "a lookup of records has an answer, not addresses");
  if (resolution->literal_family != 0) {
    lua_createtable(L, 1, 0);
    resolved_pushed(L, resolution->literal_family, resolution->literal, 1);
    lua_pushboolean(L, true);
    lua_pushboolean(L, true);
    return 3;
  }
  lua_createtable(L, 4, 0);
  resolved_listed(L, resolution);
  /* One query for both families is the first, and the second is done. */
  bool four = resolution->queries[0].done;
  lua_pushboolean(L, four);
  lua_pushboolean(L, resolution->queries[1].done && (four || resolution->queries[0].family != AF_UNSPEC));
  return 3;
}

/* searches: whether the name has search domains it was not asked
 * under. */
static int lookup_searches (lua_State *L) {
  lua_pushboolean(L, lookup_open(L)->searches);
  return 1;
}

static void lookup_released (struct lookup *lookup) {
  struct resolution *resolution = lookup->resolution;
  lookup->resolution = NULL;
  if (resolution != NULL) resolution_release(resolution);
}

/* close, __close and __gc: ends the lookup, once. */
static int lookup_release (lua_State *L) {
  lookup_released(luaL_checkudata(L, 1, LOOKUP_TYPE));
  return 0;
}

/* Pushes a `Lookup` that owns nothing yet, to be handed what the caller
 * acquires next, so a raise from then on leaves it to the collector. The
 * push may raise; nothing is held yet if so. The metatable is registered
 * only once it is whole. */
static struct lookup *lookup_push (lua_State *L) {
  struct lookup *lookup = lua_newuserdatauv(L, sizeof *lookup, 0);
  lookup->resolution = NULL;
  if (luaL_getmetatable(L, LOOKUP_TYPE) == LUA_TNIL) {
    lua_pop(L, 1);
    lua_createtable(L, 0, 13);
    static const luaL_Reg methods[] = {
      { "step", lookup_step }, { "wait", lookup_wait },
      { "partial", lookup_partial }, { "searches", lookup_searches },
      { "result", lookup_result }, { "answer", lookup_answer }, { "incomplete", lookup_incomplete }, { "close", lookup_release }, { "__close", lookup_release },
      { "__gc", lookup_release }, { NULL, NULL },
    };
    luaL_setfuncs(L, methods, 0);
    lua_pushliteral(L, LOOKUP_TYPE);
    lua_setfield(L, -2, "__name");
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    lua_pushvalue(L, -1);
    lua_setfield(L, LUA_REGISTRYINDEX, LOOKUP_TYPE);
  }
  lua_setmetatable(L, -2);
  return lookup;
}

/* Starts the lookup of records `resolution` holds on its channel: one
 * query of the type it asks, under the search domains as an address's
 * is. 0 or the failure the lookup ends with, as [`lookup_begin`] says. */
static int records_begin (const char *name, struct resolution *resolution) {
  struct family_query *query = &resolution->queries[0];
  query->resolution = resolution;
  query->family = AF_UNSPEC;
  resolution->queries[1].resolution = resolution;
  resolution->queries[1].family = AF_UNSPEC;
  resolution->queries[1].done = true;
  resolution->queries[1].status = ARES_ENODATA;
  ares_dns_record_t *question = NULL;
  ares_status_t status = ares_dns_record_create(&question, 0, ARES_FLAG_RD, ARES_OPCODE_QUERY, ARES_RCODE_NOERROR);
  if (status != ARES_SUCCESS) return (int)status;
  status = ares_dns_record_query_add(question, name, (ares_dns_rec_type_t)resolution->record_type, ARES_CLASS_IN);
  /* A name no query can hold (a label past 63 bytes, a name past 255)
   * fails as an address lookup's does, before any is sent: c-ares
   * would end the search with a failure of its own words. */
  unsigned char *written = NULL;
  size_t written_size = 0;
  if (status == ARES_SUCCESS) status = ares_dns_write(question, &written, &written_size);
  if (written != NULL) ares_free_string(written);
  /* The search keeps a copy of the question; it may end within the
   * call, having called `answered`. */
  if (status == ARES_SUCCESS) status = ares_search_dnsrec(resolution->channel, question, answered, query);
  ares_dns_record_destroy(question);
  if (status != ARES_SUCCESS && !query->done) return (int)status;
  return 0;
}

/* Whether `name` is asked as written before any search domain, which
 * `channel`'s configuration says: it ends with a dot, has as many dots
 * as `ndots`, or there is no domain. `resolution->searches` is then
 * whether the domains are asked after. A configuration that cannot be
 * read counts as one that searches first. */
static bool asked_as_written (const char *name, struct resolution *resolution) {
  size_t size = strlen(name);
  if (name[size - 1] == '.') return true;
  int dots = 0;
  for (size_t at = 0; at < size; at++) {
    if (name[at] == '.') dots++;
  }
  struct ares_options options;
  memset(&options, 0, sizeof options);
  int mask = 0;
  bool first = false;
  if (ares_save_options(resolution->channel, &options, &mask) == ARES_SUCCESS) {
    first = options.ndomains == 0 || dots >= options.ndots;
    resolution->searches = first && options.ndomains > 0;
  }
  ares_destroy_options(&options);
  return first;
}

/* Starts the lookup `resolution` holds: the channel and the query.
 * `servers` is c-ares's server list, NULL for the system's. 0 or the
 * failure the lookup ends with, as [`resolve_failed`] reads it: a c-ares
 * status, or an errno negated. */
static int lookup_begin (const char *name, int timeout, const char *servers, const char *hosts,
                         bool complete, bool apart, struct resolution *resolution) {
  /* c-ares needs no library initialization off Windows
   * (ares_library_initialized returns success). */
  struct ares_options options;
  memset(&options, 0, sizeof options);
  int mask = ARES_OPT_FLAGS | ARES_OPT_TRIES | ARES_OPT_SOCK_STATE_CB;
  /* A complete lookup asks the name as written: under search domains
   * each family's query would walk them on its own, and the two could
   * answer under different domains. */
  options.flags = ARES_FLAG_NOALIASES | (complete ? ARES_FLAG_NOSEARCH : 0);
  options.tries = 2;
  /* A lookup whose caller names its servers reads none of the system's
   * resolver configuration: patch/cares/ reads an empty resolv.conf path
   * as no resolv.conf, nsswitch.conf, configd, LOCALDOMAIN or
   * RES_OPTIONS, so a process granted none of it -- the sandbox's relay
   * -- resolves as one that is. It asks the name as written: c-ares
   * would otherwise search under the domain of the host's own name. */
  if (servers != NULL) {
    mask |= ARES_OPT_RESOLVCONF;
    options.resolvconf_path = (char *)"";
    options.flags |= ARES_FLAG_NOSEARCH;
  }
  options.sock_state_cb = socket_state;
  options.sock_state_cb_data = resolution;
  /* A channel serves one lookup, so its query cache would never answer;
   * off, a query's cache key is never built, whose failure c-ares
   * reports as ENOMEM (a name under a search domain past 255 bytes). */
  mask |= ARES_OPT_QUERY_CACHE;
  options.qcache_max_ttl = 0;
  if (timeout >= 0) {
    mask |= ARES_OPT_TIMEOUTMS;
    options.timeout = timeout < 2 ? 1 : timeout / 2;
  }
  if (hosts != NULL) {
    mask |= ARES_OPT_HOSTS_FILE;
    options.hosts_path = (char *)hosts;
  }
  int status = ares_init_options(&resolution->channel, &options, mask);
  if (status != ARES_SUCCESS) {
    resolution->channel = NULL;
    return status;
  }
  if (servers != NULL && ares_set_servers_ports_csv(resolution->channel, servers) != ARES_SUCCESS) return -EINVAL;
  if (resolution->record_type != 0) return records_begin(name, resolution);
  /* A lookup apart asks the name as written alone, so that both families'
   * addresses are of one name: a last dot keeps c-ares off the domains. */
  bool split = complete || (apart && (servers != NULL || asked_as_written(name, resolution)));
  char written[RESOLVE_NAME_MAX + 2];
  if (split && !complete && servers == NULL && name[strlen(name) - 1] != '.') {
    snprintf(written, sizeof written, "%s.", name);
  } else {
    snprintf(written, sizeof written, "%s", name);
  }
  /* A complete lookup, or one apart, asks each family in a query of its own, as
   * ares_getaddrinfo with AF_UNSPEC folds one family's failure into the
   * other's success; any other asks both in one. A name the hosts file
   * holds (or "localhost") is one query either way: the file answers for
   * both families, where a query of one family that the file has no
   * address of would ask a server. Every query is set up before the
   * first is started: one may end within its call (a hosts file entry,
   * a refused name). */
  int families[RESOLVE_FAMILIES] = { AF_INET, AF_INET6 };
  int asked = split ? RESOLVE_FAMILIES : 1;
  for (int at = 0; at < RESOLVE_FAMILIES && asked == RESOLVE_FAMILIES; at++) {
    struct hostent *entry = NULL;
    if (ares_gethostbyname_file(resolution->channel, name, families[at], &entry) == ARES_SUCCESS) asked = 1;
    if (entry != NULL) ares_free_hostent(entry);
  }
  if (asked == 1) {
    families[0] = AF_UNSPEC;
    resolution->searches = false;
  }
  for (int at = 0; at < RESOLVE_FAMILIES; at++) {
    resolution->queries[at].resolution = resolution;
    resolution->queries[at].family = families[at];
    if (at >= asked) {
      resolution->queries[at].done = true;
      resolution->queries[at].status = ARES_ENODATA;
    }
  }
  for (int at = 0; at < asked; at++) {
    struct ares_addrinfo_hints hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = families[at];
    hints.ai_flags = ARES_AI_NOSORT;
    ares_getaddrinfo(resolution->channel, asked == 1 ? name : written, NULL, &hints, resolved, &resolution->queries[at]);
  }
  return 0;
}

/* A lookup that names no servers reads the system's own configuration:
 * on macOS, configd's through dnsinfo (ares_sysconfig_mac.c). The macOS
 * legs run cosmic/net_resolve_test.tl (ci/darwin-tests.txt), which looks
 * up a name that way and checks the servers listed are those configd
 * gives. */
COSMIC_SYSCALL(lookup, 7) {
  size_t size = 0;
  const char *name = luaL_checklstring(L, 1, &size);
  int timeout = cosmic_checkint(L, 2);
  luaL_argcheck(L, timeout >= -1, 2, "timeout is out of range");
  const char *servers = lua_isnoneornil(L, 3) ? NULL : luaL_checkstring(L, 3);
  /* Read before anything is pushed: past the arguments, the top of the
   * stack is the lookup's. */
  bool hosts_given = !lua_isnoneornil(L, 4);
  bool complete = lua_toboolean(L, 5);
  bool apart = lua_toboolean(L, 7);
  int record_type = 0;
  if (!lua_isnoneornil(L, 6)) {
    record_type = cosmic_checkint(L, 6);
    luaL_argcheck(L, record_type >= 1 && record_type <= 65535, 6, "the record type is not 1 to 65535");
  }
  const char *hosts = hosts_given ? cosmic_path(L, 4) : NULL;
  if (resolve_refused(name, size) || (hosts_given && hosts == NULL)) return cosmic_fail (L, EINVAL);
  struct lookup *lookup = lookup_push(L);
  int owner = lua_gettop(L);
  struct resolution *resolution = cosmic_calloc(1, sizeof *resolution);
  if (resolution == NULL) return cosmic_fail (L, ENOMEM);
  lookup->resolution = resolution;
  resolution->record_type = record_type;
  if (record_type == 0 && numeric_literal(name, size, &resolution->literal_family, resolution->literal)) {
    resolution->done = true;
    lua_pushvalue(L, owner);
    return 1;
  }
  int failure = lookup_begin(name, timeout, servers, hosts, complete, apart, resolution);
  if (failure > 0) return resolve_failed (L, failure);
  if (failure < 0) return cosmic_fail (L, -failure);
  lua_pushvalue(L, owner);
  return 1;
}


/* What a `nameservers` call holds, released on every way out. */
struct listing {
  ares_channel_t *channel;
  char *listed;
};

static void listing_release (void *resource) {
  struct listing *listing = resource;
  if (listing->listed != NULL) ares_free_string(listing->listed);
  if (listing->channel != NULL) ares_destroy(listing->channel);
  cosmic_free(listing);
}

COSMIC_SYSCALL(nameservers, 1) {
  const char *path = lua_isnoneornil(L, 1) ? NULL : cosmic_path(L, 1);
  /* An empty path reads no configuration (patch/cares/): no file. */
  if (!lua_isnoneornil(L, 1) && (path == NULL || path[0] == '\0')) return cosmic_fail (L, EINVAL);
  struct cosmic_guard *guard = cosmic_guard_push(L, listing_release);
  struct listing *listing = cosmic_calloc(1, sizeof *listing);
  if (listing == NULL) return cosmic_fail (L, ENOMEM);
  guard->resource = listing;
  struct ares_options options;
  memset(&options, 0, sizeof options);
  int mask = 0;
  if (path != NULL) {
    mask |= ARES_OPT_RESOLVCONF;
    options.resolvconf_path = (char *)path;
  }
  int status = ares_init_options(&listing->channel, &options, mask);
  if (status != ARES_SUCCESS) {
    listing->channel = NULL;
    return cosmic_fail(L, status == ARES_ENOMEM ? ENOMEM : status == ARES_EFILE ? EACCES : EIO);
  }
  listing->listed = ares_get_servers_csv(listing->channel);
  if (listing->listed == NULL) return cosmic_fail (L, ENOMEM);
  lua_pushstring(L, listing->listed);
  return 1;
}

/* The table is filled from the header's own entries, as core/syscalls.c
 * fills its own. */
#undef COSMIC_SYSCALL
#undef COSMIC_CONSTANT
#define COSMIC_SYSCALL(name, arity)                                      \
  lua_pushcfunction(L, cosmic_sys_##name);                               \
  lua_setfield(L, -2, #name)
#define COSMIC_CONSTANT(name)                                            \
  lua_pushinteger(L, name);                                              \
  lua_setfield(L, -2, #name);

void cosmic_socket_push (lua_State *L, int fd) {
  struct owned *owned = owner_push(L, 0);
  owned->fd = fd;
}

int cosmic_open_socket (lua_State *L) {
  lua_newtable(L);
#include "socket.h"
  return 1;
}
