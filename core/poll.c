/* The syscall table's `poll`, apart from core/syscalls.c, so that a core
 * for a system with few of its calls has this one. */

#define _XOPEN_SOURCE 700

#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>

#include "check.h"
#include "fail.h"
#include "lauxlib.h"
#include "syscalls.h"
#include "wait.h"

/* One entry of `poll`'s argument: its descriptor, and where it is in
 * the argument, so the entries sorted by descriptor can be filled in
 * place. */
struct poll_entry {
  int fd;
  int at;
};

/* Orders entries by descriptor; the order among one descriptor's
 * entries does not matter. */
static int poll_entry_order (const void *a, const void *b) {
  const struct poll_entry *left = a, *right = b;
  return (left->fd > right->fd) - (left->fd < right->fd);
}

/* What `poll` keeps while it waits, at 4 on its stack: `given` entries of
 * `fds`, which has room for `count`, then the entries, each entry's place
 * in `fds`, and its own mask. */
struct poll_block {
  int count;
  nfds_t given;
  struct pollfd fds[];
};

/* Asks the kernel, waiting at most `timeout`, and answers each entry. */
static int poll_answered (lua_State *L, int timeout) {
  struct poll_block *block = lua_touserdata(L, 4);
  int count = block->count;
  struct pollfd *fds = block->fds;
  const int *slot = (const int *)((struct poll_entry *)(fds + count) + count);
  const short *wanted = (const short *)(slot + count);
  /* An interrupted wait is treated as a wait that found nothing, so the
   * caller's loop gets to look at whatever the signal meant. */
  if (poll(fds, block->given, timeout) < 0) {
#if defined(__wasm__)
    /* The host has no thread to hold, and does not pause this one. */
    if (errno == EDEADLK)
      return luaL_error(L, "this page can have a program wait for a descriptor only in its main function or in a task of "
                           "`cosmic.poll`, not in another coroutine or under a call of C");
#endif
    if (errno != EINTR) return cosmic_fail(L, errno);
    for (nfds_t k = 0; k < block->given; k++) fds[k].revents = 0;
  }
  lua_createtable(L, count, 0);
  for (int i = 0; i < count; i++) {
    short answer = 0;
    if (slot[i] >= 0)
      answer = (short)(fds[slot[i]].revents & (wanted[i] | POLLERR | POLLHUP | POLLNVAL));
    lua_pushinteger(L, answer);
    lua_rawseti(L, -2, i + 1);
  }
  return 1;
}

static int poll_resumed (lua_State *L, int status, lua_KContext context) {
  (void)status;
  (void)context;
  return poll_answered(L, 0);
}

/* The kernel is given each descriptor once, asked for every event any
 * of its entries wants, and each entry gets what happened masked to
 * its own events, as Linux reports a descriptor given twice: macOS
 * reports only one entry of such a descriptor and leaves the other 0,
 * so no caller could give one twice there. -1 is left out, and
 * gets 0. */
COSMIC_SYSCALL(poll, 3) {
  lua_settop(L, 3);
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TTABLE);
  lua_Integer timeout = luaL_checkinteger(L, 3);
  if (timeout < -1 || timeout > INT_MAX)
    return luaL_argerror(L, 3, "timeout is out of range");
  lua_Integer count = (lua_Integer)lua_rawlen(L, 1);
  if (count > INT_MAX) return luaL_argerror(L, 1, "too many descriptors");
  if ((lua_Integer)lua_rawlen(L, 2) != count)
    return luaL_argerror(L, 2, "one event mask per descriptor");
  size_t each = sizeof(struct pollfd) + sizeof(struct poll_entry) + sizeof(int) + sizeof(short);
  /* A block Lua owns, not a C allocation: a refused descriptor below
   * raises part-way through filling it, and the collector takes it. Its
   * parts are laid out from the widest alignment down. */
  struct poll_block *block = lua_newuserdatauv(L, sizeof *block + (size_t)count * each, 0);
  struct pollfd *fds = block->fds;
  struct poll_entry *entries = (struct poll_entry *)(fds + count);
  int *slot = (int *)(entries + count);
  short *wanted = (short *)(slot + count);
  int watched = 0;
  for (lua_Integer i = 0; i < count; i++) {
    lua_rawgeti(L, 1, i + 1);
    lua_rawgeti(L, 2, i + 1);
    if (!lua_isinteger(L, -2) || !lua_isinteger(L, -1))
      return luaL_argerror(L, 1, "descriptors and masks must be integers");
    lua_Integer fd = lua_tointeger(L, -2);
    lua_Integer events = lua_tointeger(L, -1);
    if (fd < -1 || fd > INT_MAX || events < 0 || events > SHRT_MAX)
      return luaL_argerror(L, 1, "descriptor or mask is out of range");
    cosmic_argfd(L, 1, fd);
    wanted[i] = (short)events;
    slot[i] = -1;
#if defined(__wasm__)
    /* WASI has no question of a descriptor that asks for nothing. */
    if (events == 0 || fd == COSMIC_NEVER_READY) fd = -1;
#endif
    if (fd >= 0) {
      entries[watched].fd = (int)fd;
      entries[watched].at = (int)i;
      watched++;
    }
    lua_pop(L, 2);
  }
  qsort(entries, (size_t)watched, sizeof *entries, poll_entry_order);
  nfds_t given = 0;
  for (int k = 0; k < watched; k++) {
    if (given == 0 || fds[given - 1].fd != entries[k].fd) {
      fds[given].fd = entries[k].fd;
      fds[given].events = 0;
      fds[given].revents = 0;
      given++;
    }
    fds[given - 1].events = (short)(fds[given - 1].events | wanted[entries[k].at]);
    slot[entries[k].at] = (int)(given - 1);
  }
  block->count = (int)count;
  block->given = given;
  if (cosmic_wait_parks(L, fds, given, timeout < 0 ? -1 : (int64_t)timeout * 1000000))
    return lua_yieldk(L, 0, 0, poll_resumed);
#if defined(__wasm__)
  /* Nothing can end this wait, and WASI's poll refuses it by another name. */
  if (given == 0 && timeout < 0) return cosmic_fail(L, EDEADLK);
#endif
  return poll_answered(L, (int)timeout);
}
