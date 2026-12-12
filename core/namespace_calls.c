/*
 * The raw calls a sandbox's own setup makes, each returning true, or
 * false, a message and the errno (ENOSYS off Linux), as a binding of a
 * runtime failure does (core/fail.h). Nothing here confines or checks
 * beyond the arguments: a caller without the privilege for one is
 * refused by the kernel.
 *
 * Beside them, a listen and a connect at a Linux abstract unix name,
 * which cosmic.net does not reach: a test listens as a host service
 * would, and asks whether a program in a sandbox connects to it.
 */

/* glibc declares unshare and setns only to _GNU_SOURCE. */
#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include "namespace_calls.h"

#include <errno.h>
#include <stddef.h>
#include <string.h>
#include <unistd.h>
#if defined(__linux__)
#include <sched.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/un.h>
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
 * it again. */
static int abstract_connect (lua_State *L) {
#if defined(__linux__)
  socklen_t length;
  struct sockaddr_un address = abstract_address(L, 1, &length);
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return cosmic_fail_effect(L, errno);
  int failure = connect(fd, (const struct sockaddr *)&address, length) != 0 ? errno : 0;
  close(fd);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
#else
  size_t size;
  (void)abstract_name(L, 1, &size);
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

static const luaL_Reg calls[] = {
  {"mount", namespace_mount},
  {"umount2", namespace_umount2},
  {"unshare", namespace_unshare},
  {"setns", namespace_setns},
  {"chroot", namespace_chroot},
  {"abstract_listen", abstract_listen},
  {"abstract_connect", abstract_connect},
  {NULL, NULL},
};

void cosmic_add_namespace_calls (lua_State *L) {
  luaL_setfuncs(L, calls, 0);
}
