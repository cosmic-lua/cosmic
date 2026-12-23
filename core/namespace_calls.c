/*
 * The raw calls a sandbox's own setup makes, each returning true, or
 * false, a message and the errno (ENOSYS off Linux), as a binding of a
 * runtime failure does (core/fail.h). Nothing here confines or checks
 * beyond the arguments: a caller without the privilege for one is
 * refused by the kernel.
 *
 * Beside them, a listen and a connect at a Linux abstract unix name,
 * which cosmic.net does not reach: a test listens as a host service
 * would, and asks whether a program in a sandbox connects to it. And
 * the making and removal of a System V object, which cosmic has no other
 * call for and which are real on every platform.
 */

/* glibc declares unshare and setns only to _GNU_SOURCE. */
#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include "namespace_calls.h"

#include <errno.h>
#include <stddef.h>
#include <string.h>
#include <sys/ipc.h>
#include <sys/msg.h>
#include <sys/sem.h>
#include <sys/shm.h>
#include <unistd.h>
#if defined(__linux__)
#include <sched.h>
#include <sys/inotify.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/xattr.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#endif

#include "check.h"
#include "fail.h"
#include "lauxlib.h"

/* mount(source, target, fstype, flags, data): source, fstype and data may
 * be nil, for NULL. */
static int namespace_mount (lua_State *L) {
  const char *source = luaL_optstring(L, 1, NULL);
  const char *target = luaL_checkstring(L, 2);
  const char *fstype = luaL_optstring(L, 3, NULL);
  lua_Integer flags = luaL_checkinteger(L, 4);
  const char *data = luaL_optstring(L, 5, NULL);
  luaL_argcheck(L, flags >= 0, 4, "mount flags are not negative");
#if defined(__linux__)
  if (mount(source, target, fstype, (unsigned long)flags, data) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
#else
  (void)source;
  (void)target;
  (void)fstype;
  (void)data;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* umount2(target, flags). */
static int namespace_umount2 (lua_State *L) {
  const char *target = luaL_checkstring(L, 1);
  int flags = cosmic_checkint(L, 2);
#if defined(__linux__)
  if (umount2(target, flags) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)target;
  (void)flags;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* pivot_root(new_root, put_old), which no libc declares. */
static int namespace_pivot_root (lua_State *L) {
  const char *new_root = luaL_checkstring(L, 1);
  const char *put_old = luaL_checkstring(L, 2);
#if defined(__linux__)
  if (syscall(SYS_pivot_root, new_root, put_old) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)new_root;
  (void)put_old;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* unshare(flags). */
static int namespace_unshare (lua_State *L) {
  int flags = cosmic_checkint(L, 1);
#if defined(__linux__)
  if (unshare(flags) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)flags;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* setns(fd, nstype). */
static int namespace_setns (lua_State *L) {
  int fd = cosmic_checkfd(L, 1);
  int nstype = cosmic_checkint(L, 2);
#if defined(__linux__)
  if (setns(fd, nstype) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)fd;
  (void)nstype;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* chroot(path), then chdir("/") where it succeeds: a root the working
 * directory is outside of confines nothing. */
static int namespace_chroot (lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
#if defined(__linux__)
  if (chroot(path) != 0 || chdir("/") != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)path;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* The longest abstract name: Linux's sun_path, less the NUL put before
 * it. Checked on every platform, so a name is refused alike everywhere. */
#define ABSTRACT_NAME_MAX 107

/* The name at `index`, refused by raising where it is empty or too long. */
static const char *abstract_name (lua_State *L, int index, size_t *size) {
  const char *name = luaL_checklstring(L, index, size);
  luaL_argcheck(L, *size >= 1 && *size <= ABSTRACT_NAME_MAX, index, "an abstract name is 1 to 107 bytes");
  return name;
}

#if defined(__linux__)
/* The address of the abstract unix name `name`: a NUL, then the name's
 * bytes, with no NUL after them; its length in `*length`. */
static struct sockaddr_un abstract_address (lua_State *L, int index, socklen_t *length) {
  size_t size;
  const char *name = abstract_name(L, index, &size);
  struct sockaddr_un address;
  memset(&address, 0, sizeof address);
  address.sun_family = AF_UNIX;
  memcpy(address.sun_path + 1, name, size);
  *length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + size);
  return address;
}
#endif

/* A stream socket listening at the abstract unix name `name`: its
 * descriptor, which the caller closes; or nil, a message and the errno. */
static int abstract_listen (lua_State *L) {
#if defined(__linux__)
  socklen_t length;
  struct sockaddr_un address = abstract_address(L, 1, &length);
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return cosmic_fail(L, errno);
  if (bind(fd, (const struct sockaddr *)&address, length) != 0 || listen(fd, 16) != 0) {
    int failure = errno;
    close(fd);
    return cosmic_fail(L, failure);
  }
  lua_pushinteger(L, fd);
  return 1;
#else
  size_t size;
  (void)abstract_name(L, 1, &size);
  return cosmic_fail(L, ENOSYS);
#endif
}

/* Connects a stream socket to the abstract unix name `name`, and closes
 * it again; or, given `fd`, connects that unix stream socket, which the
 * caller still owns: one a program was handed, not one it made. */
static int abstract_connect (lua_State *L) {
  int handed = !lua_isnoneornil(L, 2);
  int given = handed ? cosmic_checkfd(L, 2) : -1;
#if defined(__linux__)
  socklen_t length;
  struct sockaddr_un address = abstract_address(L, 1, &length);
  int fd = handed ? given : socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return cosmic_fail_effect(L, handed ? EBADF : errno);
  int failure = connect(fd, (const struct sockaddr *)&address, length) != 0 ? errno : 0;
  if (!handed) close(fd);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
#else
  size_t size;
  (void)given;
  (void)abstract_name(L, 1, &size);
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* A socket made and left unbound, for a test to hand a program whose
 * filter lets it make none: "unix" a unix stream socket, "tcp" and "udp"
 * an IPv4 one. Its descriptor (close-on-exec), which the caller closes;
 * or nil, a message and the errno. */
static int unbound_socket (lua_State *L) {
  static const char *const kinds[] = { "unix", "tcp", "udp", NULL };
  int kind = luaL_checkoption(L, 1, NULL, kinds);
#if defined(__linux__)
  int family = kind == 0 ? AF_UNIX : AF_INET;
  int type = kind == 2 ? SOCK_DGRAM : SOCK_STREAM;
  int fd = socket(family, type | SOCK_CLOEXEC, 0);
  if (fd < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, fd);
  return 1;
#else
  (void)kind;
  return cosmic_fail(L, ENOSYS);
#endif
}

/* Connects the unix stream socket `fd`, which the caller still owns, to
 * the socket file at `path`. True, or false, a message and the errno. */
static int path_connect (lua_State *L) {
  int fd = cosmic_checkfd(L, 1);
  size_t size;
  const char *path = luaL_checklstring(L, 2, &size);
  /* Checked on every platform, as an abstract name is: Linux's sun_path
   * less its NUL. */
  luaL_argcheck(L, size >= 1 && size <= ABSTRACT_NAME_MAX, 2, "a socket path is 1 to 107 bytes");
#if defined(__linux__)
  struct sockaddr_un address;
  memset(&address, 0, sizeof address);
  address.sun_family = AF_UNIX;
  memcpy(address.sun_path, path, size);
  if (connect(fd, (const struct sockaddr *)&address, sizeof address) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)fd;
  (void)path;
  (void)size;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* Reaches port `port` of 127.0.0.1 through the IPv4 socket `fd`, which
 * the caller still owns: a stream socket connects, a datagram socket
 * sends one byte. True, or false, a message and the errno. */
static int loopback_reach (lua_State *L) {
  int fd = cosmic_checkfd(L, 1);
  lua_Integer port = luaL_checkinteger(L, 2);
  luaL_argcheck(L, port >= 1 && port <= 65535, 2, "a port is 1 to 65535");
#if defined(__linux__)
  struct sockaddr_in address;
  memset(&address, 0, sizeof address);
  address.sin_family = AF_INET;
  address.sin_port = htons((uint16_t)port);
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  int type = 0;
  socklen_t size = sizeof type;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0) return cosmic_fail_effect(L, errno);
  int failure = 0;
  if (type == SOCK_DGRAM) {
    if (sendto(fd, "x", 1, 0, (const struct sockaddr *)&address, sizeof address) != 1) failure = errno;
  } else if (connect(fd, (const struct sockaddr *)&address, sizeof address) != 0) {
    failure = errno;
  }
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
#else
  (void)fd;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* getxattr(path, name) with no room for the value: true where the file at
 * `path` has the attribute. */
static int path_attribute (lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  const char *name = luaL_checkstring(L, 2);
#if defined(__linux__)
  if (getxattr(path, name, NULL, 0) < 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)path;
  (void)name;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* An inotify watch of the file at `path`, made and closed again. */
static int path_watch (lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
#if defined(__linux__)
  int fd = inotify_init1(IN_CLOEXEC);
  if (fd < 0) return cosmic_fail_effect(L, errno);
  int failure = inotify_add_watch(fd, path, IN_CREATE) < 0 ? errno : 0;
  close(fd);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
#else
  (void)path;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

static const char *const sysv_kinds[] = { "shm", "sem", "msg", NULL };

/* Makes a System V object for this user alone: of `kind` "shm" 1 byte of
 * shared memory, "sem" one semaphore, "msg" a message queue. Its id, which
 * the caller hands sysv_remove, since it outlives the process; or nil, a
 * message and the errno. */
static int sysv_make (lua_State *L) {
  int kind = luaL_checkoption(L, 1, NULL, sysv_kinds);
  int made = kind == 0 ? shmget(IPC_PRIVATE, 1, IPC_CREAT | 0600)
           : kind == 1 ? semget(IPC_PRIVATE, 1, IPC_CREAT | 0600)
                       : msgget(IPC_PRIVATE, IPC_CREAT | 0600);
  if (made < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, made);
  return 1;
}

/* Removes the System V object of `kind` that sysv_make answered `id` for.
 * True, or false, a message and the errno. */
static int sysv_remove (lua_State *L) {
  int kind = luaL_checkoption(L, 1, NULL, sysv_kinds);
  int id = cosmic_checkint(L, 2);
  int removed = kind == 0 ? shmctl(id, IPC_RMID, NULL)
              : kind == 1 ? semctl(id, 0, IPC_RMID)
                          : msgctl(id, IPC_RMID, NULL);
  if (removed < 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

static const luaL_Reg calls[] = {
  {"mount", namespace_mount},
  {"umount2", namespace_umount2},
  {"pivot_root", namespace_pivot_root},
  {"unshare", namespace_unshare},
  {"setns", namespace_setns},
  {"chroot", namespace_chroot},
  {"abstract_listen", abstract_listen},
  {"abstract_connect", abstract_connect},
  {"unbound_socket", unbound_socket},
  {"path_connect", path_connect},
  {"loopback_reach", loopback_reach},
  {"path_attribute", path_attribute},
  {"path_watch", path_watch},
  {"sysv_make", sysv_make},
  {"sysv_remove", sysv_remove},
  {NULL, NULL},
};

void cosmic_add_namespace_calls (lua_State *L) {
  luaL_setfuncs(L, calls, 0);
}
