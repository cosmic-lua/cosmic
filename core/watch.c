/* Watches of files: inotify on Linux, a kqueue on macOS. What stands on
 * these, and says when a path changed, is [`cosmic.watch`]; a page's are in
 * core/wasm/process.c. */

#if defined(__APPLE__)
/* O_EVTONLY, O_SYMLINK and kqueue are outside POSIX. */
#define _DARWIN_C_SOURCE
#endif
#define _XOPEN_SOURCE 700

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/inotify.h>
#else
#include <sys/event.h>
#include <sys/types.h>
#endif

#include "check.h"
#include "fail.h"
#include "lauxlib.h"
#include "sqlite.h"
#include "syscalls.h"

/* The most reads of one `watch_read`, so that a program that never stops
 * writing does not hold its caller: what is left keeps the queue readable. */
#define READS_MOST 64

COSMIC_SYSCALL(watch_open, 0) {
#if defined(__linux__)
  int fd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
  if (fd < 0) return cosmic_fail(L, errno);
#else
  int fd = kqueue();
  if (fd < 0) return cosmic_fail(L, errno);
  if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) {
    int number = errno;
    close(fd);
    return cosmic_fail(L, number);
  }
#endif
  lua_pushinteger(L, fd);
  return 1;
}

COSMIC_SYSCALL(watch_add, 3) {
  int queue = cosmic_checkfd(L, 1);
  const char *path = cosmic_path(L, 2);
  luaL_checktype(L, 3, LUA_TBOOLEAN);
  bool whole = lua_toboolean(L, 3);
  if (path == NULL) return cosmic_fail(L, EINVAL);
#if defined(__linux__)
  /* IN_ATTRIB of a file is also how it says that a name of it went: one
   * that is open elsewhere is not deleted yet. */
  uint32_t mask = IN_DELETE_SELF | IN_MOVE_SELF | IN_DONT_FOLLOW | IN_MASK_ADD;
  if (whole) mask |= IN_MODIFY | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO;
  int id = inotify_add_watch(queue, path, mask);
  if (id < 0) return cosmic_fail(L, errno);
#else
  /* The file is watched by a descriptor of its own, which is its number. */
  int id = open(path, O_EVTONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC);
  if (id < 0) return cosmic_fail(L, errno);
  unsigned notes = NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE;
  if (whole) notes |= NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB;
  struct kevent change;
  EV_SET(&change, (uintptr_t)id, EVFILT_VNODE, EV_ADD | EV_CLEAR, notes, 0, NULL);
  if (kevent(queue, &change, 1, NULL, 0, NULL) != 0) {
    int number = errno;
    cosmic_close_file(id);
    return cosmic_fail(L, number);
  }
#endif
  lua_pushinteger(L, id);
  return 1;
}

COSMIC_SYSCALL(watch_remove, 2) {
  int queue = cosmic_checkfd(L, 1);
  lua_Integer id = luaL_checkinteger(L, 2);
  luaL_argcheck(L, id > 0 && id <= INT_MAX, 2, "a number that `watch_add` gave");
#if defined(__linux__)
  if (inotify_rm_watch(queue, (int)id) != 0) return cosmic_fail_effect(L, errno);
#else
  cosmic_argfd(L, 2, id);
  /* A file that SQLite holds a lock on keeps its descriptor
   * (cosmic_close_file), so that the queue is told by itself. */
  struct kevent change;
  EV_SET(&change, (uintptr_t)id, EVFILT_VNODE, EV_DELETE, 0, 0, NULL);
  (void)kevent(queue, &change, 1, NULL, 0, NULL);
  if (cosmic_close_file((int)id) != 0) return cosmic_fail_effect(L, errno);
#endif
  return cosmic_ok(L);
}

COSMIC_SYSCALL(watch_read, 1) {
  int queue = cosmic_checkfd(L, 1);
  lua_newtable(L);
  lua_Integer count = 0;
#if defined(__linux__)
  _Alignas(struct inotify_event) char room[4096];
  for (int reads = 0; reads < READS_MOST; reads++) {
    ssize_t got = read(queue, room, sizeof room);
    if (got < 0 && errno == EINTR) continue;
    if (got < 0 && errno != EAGAIN) return cosmic_fail(L, errno);
    if (got <= 0) break;
    for (char *at = room; at < room + got;) {
      const struct inotify_event *event = (const struct inotify_event *)(void *)at;
      /* An event with a name is of a file in the directory. */
      bool moved = event->len == 0 &&
        (event->mask & (IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | IN_UNMOUNT | IN_IGNORED)) != 0;
      lua_Integer id = (event->mask & IN_Q_OVERFLOW) != 0 ? 0 : event->wd;
      lua_pushinteger(L, moved ? -id : id);
      lua_rawseti(L, -2, ++count);
      at += sizeof *event + event->len;
    }
  }
#else
  struct kevent events[64];
  const struct timespec now = {0, 0};
  for (int reads = 0; reads < READS_MOST; reads++) {
    int got = kevent(queue, NULL, 0, events, 64, &now);
    if (got < 0 && errno == EINTR) continue;
    if (got < 0) return cosmic_fail(L, errno);
    for (int i = 0; i < got; i++) {
      bool moved = (events[i].fflags & (NOTE_ATTRIB | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)) != 0;
      lua_Integer id = (lua_Integer)events[i].ident;
      lua_pushinteger(L, moved ? -id : id);
      lua_rawseti(L, -2, ++count);
    }
    if (got < 64) break;
  }
#endif
  return 1;
}
