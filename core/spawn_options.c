/* Reads `spawn`'s options: its fields, the sandbox and the credentials,
 * each checked before anything is made for the child. */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _XOPEN_SOURCE 700

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/types.h>

#include "check.h"
#include "fail.h"
#include "lauxlib.h"
#include "process.h"
#include "sandbox.h"
#include "syscalls.h"
#include "spawn_options.h"

/* Whether `name` is absolute with no empty, `.` or `..` component, so it
 * names the same place under another root as under this one. */
bool plain_name (const char *name) {
  if (name[0] != '/') return false;
  for (const char *at = name; *at != '\0'; at++) {
    if (*at != '/') continue;
    const char *next = at + 1;
    if (*next == '/') return false;
    if (next[0] == '.' && (next[1] == '/' || next[1] == '\0')) return false;
    if (next[0] == '.' && next[1] == '.' && (next[2] == '/' || next[2] == '\0')) return false;
  }
  return true;
}

/* The fields of `spawn`'s options, its one argument, in the order its
 * start reads them: [`unpack_options`] places field k at stack slot k + 1,
 * and every refusal names the field, as argument 1. */
const char *const SPAWN_FIELDS[] = {
  "path", "argv", "environment", "cwd", "stdin", "stdout", "stderr", "process_group", "fds",
  "sandbox", "credentials", "terminal", "ends_with_parent",
};
_Static_assert(sizeof SPAWN_FIELDS / sizeof SPAWN_FIELDS[0] == SPAWN_FIELD_COUNT,
               "SPAWN_FIELD_COUNT counts SPAWN_FIELDS");

/* Raises, naming `what` and the key, for a key of the table at `table`
 * that `known` does not list, whole, NUL and all: a misspelled sandbox
 * field passed over would start the child without the hold its caller
 * asked for. A table with a metatable raises too, since its fields are
 * read raw and one its metatable answers for would be passed over. */
static void refuse_unknown_keys (lua_State *L, int table, const char *const *known, size_t count,
                                 const char *what) {
  table = lua_absindex(L, table);
  if (lua_getmetatable(L, table))
    luaL_argerror(L, 1, lua_pushfstring(L, "%s: must be a plain table, with no metatable", what));
  lua_pushnil(L);
  while (lua_next(L, table) != 0) {
    lua_pop(L, 1);
    bool listed = false;
    if (lua_type(L, -1) == LUA_TSTRING) {
      size_t length;
      const char *key = lua_tolstring(L, -1, &length);
      for (size_t i = 0; i < count && !listed; i++)
        listed = strlen(known[i]) == length && memcmp(key, known[i], length) == 0;
      if (!listed)
        luaL_argerror(L, 1, lua_pushfstring(L, "%s: %s is not one of its fields", what, key));
    } else {
      luaL_argerror(L, 1, lua_pushfstring(L, "%s: a key of type %s is not one of its fields", what,
                                          luaL_typename(L, -1)));
    }
  }
}

/* `spawn`'s options, argument 1, checked for keys it does not take and
 * read into stack slots 1 to SPAWN_FIELD_COUNT in the order of
 * `SPAWN_FIELDS`, nil for a field left out, so each part of the start
 * reads its field by its slot. The options table is left above them. */
void unpack_options (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  /* A C function is promised LUA_MINSTACK free slots beyond its
   * arguments, and the start after this pushes as many as it did when
   * its fields came as arguments: room for the fields comes first. */
  luaL_checkstack(L, SPAWN_FIELD_COUNT + LUA_MINSTACK, "spawn's options");
  refuse_unknown_keys(L, 1, SPAWN_FIELDS, SPAWN_FIELD_COUNT, "options");
  lua_settop(L, 1);
  for (int i = 0; i < SPAWN_FIELD_COUNT; i++) {
    lua_pushstring(L, SPAWN_FIELDS[i]);
    lua_rawget(L, 1);
  }
  lua_rotate(L, 1, -1);
}


/* The name an unveiled path is bound at, the string at -1 (`what`
 * names it in an error): absolute, plain, not /, beneath no /.old (the
 * root's own, where the old root is put aside as it pivots). That no
 * other path is bound at it too is [`refuse_shared_names`]'s, once
 * every name is read. */
static const char *bound_name (lua_State *L, const char *what,
                               const char *refused, const char *old_refused) {
  const char *name = plain_field(L, -1, 1, "sandbox", what);
  size_t length = strlen(name);
  if (!plain_name(name) || length < 2 || name[length - 1] == '/')
    luaL_argerror(L, 1, lua_pushfstring(L, "sandbox: %s", refused));
  if (strcmp(name, "/.old") == 0 || strncmp(name, "/.old/", 6) == 0)
    luaL_argerror(L, 1, lua_pushfstring(L, "sandbox: %s", old_refused));
  return name;
}

int compare_names (const void *a, const void *b) {
  return strcmp(*(const char *const *)a, *(const char *const *)b);
}

/* Raises where two of the unveiled paths `o` holds are bound at one
 * name: the names sorted once, in memory Lua owns, and each beside the
 * next compared, so thousands of binds are not compared pair by pair. */
static void refuse_shared_names (lua_State *L, const struct spawn_options *o) {
  const char **bound = lua_newuserdatauv(L, ((size_t)o->unveil_count + 1) * sizeof *bound, 0);
  size_t count = 0;
  for (int i = 0; i < o->unveil_count; i++) {
    if (o->unveiled_at[i] != NULL) bound[count++] = o->unveiled_at[i];
  }
  qsort(bound, count, sizeof *bound, compare_names);
  for (size_t i = 1; i < count; i++) {
    if (strcmp(bound[i - 1], bound[i]) == 0) luaL_argerror(L, 1, "sandbox: two paths are bound at one name");
  }
  lua_pop(L, 1);
}

/* Reads the sandbox's `unveil`, the table on top, into `o`. Raises for a
 * malformed one. */
static void read_unveil (lua_State *L, struct spawn_options *o) {
  static const char *const known[] = { "binds", "tmp", "tmp_exec", "above" };
  refuse_unknown_keys(L, -1, known, sizeof known / sizeof known[0], "sandbox: unveil");
  o->unveiling = 1;
  lua_pushliteral(L, "binds");
  lua_rawget(L, -2);
  if (!lua_istable(L, -1)) luaL_argerror(L, 1, "sandbox: unveil's binds must be a list");
  /* Room for each path, made once from their count: Lua owns it, so an
   * error below frees it. */
  lua_Integer wanted = (lua_Integer)lua_rawlen(L, -1);
  if (wanted > UNVEIL_MAX) luaL_argerror(L, 1, "sandbox: too many unveiled paths");
  size_t room = (size_t)wanted + 1;
  char *block = lua_newuserdatauv(L, room * (2 * sizeof(char *) + 6 * sizeof(int)), 0);
  lua_replace(L, o->unveil_anchor);
  o->unveiled = (const char **)block;
  o->unveiled_at = o->unveiled + room;
  o->unveiled_writable = (int *)(o->unveiled_at + room);
  o->unveiled_noexec = o->unveiled_writable + room;
  o->unveiled_idmap = o->unveiled_noexec + room;
  o->unveiled_over = o->unveiled_idmap + room;
  o->unveiled_movable = o->unveiled_over + room;
  o->unveiled_fd = o->unveiled_movable + room;
  o->unveil_room = (int)room;
  for (lua_Integer i = 1; i <= wanted; i++) {
    lua_rawgeti(L, -1, i);
    if (!lua_istable(L, -1)) luaL_argerror(L, 1, "sandbox: a bind is a table");
    static const char *const bind_known[] = { "path", "at", "writable", "noexec", "fd", "idmap", "over", "movable" };
    refuse_unknown_keys(L, -1, bind_known, sizeof bind_known / sizeof bind_known[0], "sandbox: a bind");
    if (o->unveil_count >= o->unveil_room) luaL_argerror(L, 1, "sandbox: too many unveiled paths");
    lua_pushliteral(L, "path");
    lua_rawget(L, -2);
    const char *bind_path = plain_field(L, -1, 1, "sandbox", "a bind's path");
    if (bind_path[0] != '/') luaL_argerror(L, 1, "sandbox: a bind's path must be absolute");
    lua_pushliteral(L, "at");
    lua_rawget(L, -3);
    const char *bind_at = NULL;
    if (!lua_isnil(L, -1))
      bind_at = bound_name(L, "the name a bind is at",
                           "a bind is at an absolute name, plain, and not /",
                           "a bind is at no name beneath /.old");
    int at = o->unveil_count;
    lua_pushliteral(L, "writable");
    lua_rawget(L, -4);
    o->unveiled_writable[at] = lua_toboolean(L, -1);
    lua_pushliteral(L, "noexec");
    lua_rawget(L, -5);
    o->unveiled_noexec[at] = lua_toboolean(L, -1);
    lua_pushliteral(L, "idmap");
    lua_rawget(L, -6);
    o->unveiled_idmap[at] = lua_toboolean(L, -1);
    if (o->unveiled_idmap[at]) o->idmapping = 1;
    lua_pushliteral(L, "over");
    lua_rawget(L, -7);
    o->unveiled_over[at] = lua_toboolean(L, -1);
    if (o->unveiled_over[at] && o->unveiled_idmap[at])
      luaL_argerror(L, 1, "sandbox: a bind with over is mapped as what it is over, not idmapped");
    lua_pushliteral(L, "movable");
    lua_rawget(L, -8);
    o->unveiled_movable[at] = lua_toboolean(L, -1);
    /* A descriptor this process holds on the file: the root binds the
     * file it holds, which this process may have checked, and fails
     * the start where the path names another by the time the child
     * binds it (`resolve_unveiled`). */
    lua_pushliteral(L, "fd");
    lua_rawget(L, -9);
    o->unveiled_fd[at] = -1;
    if (!lua_isnil(L, -1)) {
      if (!lua_isinteger(L, -1)) luaL_argerror(L, 1, "sandbox: a bind's fd must be a descriptor");
      lua_Integer given = lua_tointeger(L, -1);
      if (given < 0 || given > INT_MAX) luaL_argerror(L, 1, "sandbox: a bind's fd must be a descriptor");
      cosmic_argfd(L, 1, given);
      int bind_fd = (int)given;
      if (fcntl(bind_fd, F_GETFD) < 0) luaL_argerror(L, 1, "sandbox: a bind's fd must be open");
      if (o->unveiled_idmap[at]) luaL_argerror(L, 1, "sandbox: a bind with an fd cannot be idmapped");
      if (o->unveiled_over[at]) luaL_argerror(L, 1, "sandbox: a bind with an fd is not over another");
#if !defined(__linux__)
      luaL_argerror(L, 1, "sandbox: a bind's fd is Linux's alone");
#endif
      o->unveiled_fd[at] = bind_fd;
    }
    o->unveiled[at] = bind_path;
    o->unveiled_at[at] = bind_at;
    o->unveil_count++;
    lua_pop(L, 9);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "tmp");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_isinteger(L, -1) || lua_tointeger(L, -1) < 1)
      luaL_argerror(L, 1, "sandbox: unveil's tmp is a size in bytes, at least 1");
    o->tmp_bytes = (unsigned long)lua_tointeger(L, -1);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "tmp_exec");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_isboolean(L, -1)) luaL_argerror(L, 1, "sandbox: unveil's tmp_exec must be a boolean");
    o->tmp_exec = lua_toboolean(L, -1);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "above");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    o->root_above = plain_field(L, -1, 1, "sandbox", "unveil's above");
    if (o->root_above[0] != '/') luaL_argerror(L, 1, "sandbox: unveil's above must be absolute");
  }
  lua_pop(L, 1);
  refuse_shared_names(L, o);
}

/* Reads the sandbox's `relay`, the table on top, into `o`. Raises for a
 * malformed one; returns 0, or the errno of a channel that is not open. */
static int read_relay (lua_State *L, struct spawn_options *o) {
  static const char *const known[] = { "fd", "ports" };
  refuse_unknown_keys(L, -1, known, sizeof known / sizeof known[0], "sandbox: relay");
  lua_pushliteral(L, "fd");
  lua_rawget(L, -2);
  if (!lua_isinteger(L, -1)) return luaL_argerror(L, 1, "sandbox: relay's fd must be a descriptor");
  lua_Integer channel = lua_tointeger(L, -1);
  /* Below 3 it would be a stdio descriptor the child may leave inherited. */
  if (channel < 3 || channel > INT_MAX)
    return luaL_argerror(L, 1, "sandbox: relay's fd is out of range: 3 or more");
  cosmic_argfd(L, 1, channel);
  o->relay_channel = (int)channel;
  lua_pop(L, 1);
  lua_pushliteral(L, "ports");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1) || lua_rawlen(L, -1) != 2)
      return luaL_argerror(L, 1, "sandbox: relay's ports are two ports");
    for (int i = 0; i < 2; i++) {
      lua_rawgeti(L, -1, i + 1);
      if (!lua_isinteger(L, -1)) return luaL_argerror(L, 1, "sandbox: a relay port is an integer");
      lua_Integer port = lua_tointeger(L, -1);
      if (port < 1 || port > 65535) return luaL_argerror(L, 1, "sandbox: a relay port is 1 to 65535");
      o->relay_ports[i] = (int)port;
      lua_pop(L, 1);
    }
    if (o->relay_ports[0] == o->relay_ports[1])
      return luaL_argerror(L, 1, "sandbox: a relay's two ports differ");
  }
  lua_pop(L, 1);
  if (!o->offline)
    return luaL_argerror(L, 1, "sandbox: relay requires offline: its listeners are bound in the "
                         "network namespace of the child's own");
  if (fcntl(o->relay_channel, F_GETFD) < 0) return errno;
  return 0;
}

/* The boolean `key` of the sandbox, false where it is nil. Raises for
 * any other value. */
static int sandbox_flag (lua_State *L, const char *key, const char *refused) {
  lua_pushstring(L, key);
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1) && !lua_isboolean(L, -1)) luaL_argerror(L, 1, lua_pushfstring(L, "sandbox: %s", refused));
  int value = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return value;
}

#if defined(__APPLE__)
/* Reads the sandbox's `seatbelt`, the table on top, into `o`. Raises for
 * a malformed one; returns 0, or the results it pushed where this
 * process cannot give a child a profile of its own. */
static int read_seatbelt (lua_State *L, struct spawn_options *o) {
  if (!lua_istable(L, -1))
    return luaL_argerror(L, 1, "sandbox: seatbelt must be a table of a profile and its parameters");
  static const char *const known[] = { "profile", "parameters", "boot" };
  refuse_unknown_keys(L, -1, known, sizeof known / sizeof known[0], "sandbox: seatbelt");
  lua_pushliteral(L, "profile");
  lua_rawget(L, -2);
  o->seatbelt_profile = plain_field(L, -1, 1, "sandbox", "a seatbelt profile");
  if (o->seatbelt_profile[0] == '\0') return luaL_argerror(L, 1, "sandbox: a seatbelt profile is empty");
  /* Before anything is made for the child: the trampoline's profile
   * would be a second one in a process this one's profile holds. */
  int unknown = 0;
  int holding = seatbelt_holding(&unknown);
  if (holding != 0) {
    lua_pushnil(L);
    if (holding > 0)
      lua_pushliteral(L, "this process is held by a Seatbelt profile, one it applied "
                      "(Sandbox.restrict) or was started under, and macOS applies no "
                      "second profile to a child of it: start the child without a "
                      "policy, held by this process's own profile");
    else
      lua_pushfstring(L, "whether a Seatbelt profile holds this process cannot be told "
                      "(sandbox_check: %s), and a child's profile would be a second one "
                      "where one does", cosmic_errno_describe(unknown, NULL));
    lua_pushinteger(L, holding > 0 ? EPERM : unknown);
    return 3;
  }
  lua_pushliteral(L, "boot");
  lua_rawget(L, -3);
  o->seatbelt_boot = lua_toboolean(L, -1);
  lua_pop(L, 1);
  lua_pushliteral(L, "parameters");
  lua_rawget(L, -3);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1))
      return luaL_argerror(L, 1, "sandbox: a seatbelt's parameters are a table of names and values");
    size_t given = 0;
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      lua_pop(L, 1);
      if (++given > SEATBELT_PARAMETER_MAX)
        return luaL_argerror(L, 1, "sandbox: too many seatbelt parameters");
    }
    o->seatbelt_words = lua_newuserdatauv(L, (2 * given + 1) * sizeof *o->seatbelt_words, 0);
    lua_replace(L, o->seatbelt_anchor);
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      if (lua_type(L, -2) != LUA_TSTRING)
        return luaL_argerror(L, 1, "sandbox: a seatbelt parameter's name must be a string");
      if ((size_t)o->seatbelt_count >= 2 * given)
        return luaL_argerror(L, 1, "sandbox: too many seatbelt parameters");
      o->seatbelt_words[o->seatbelt_count++] = plain_field(L, -2, 1, "sandbox", "a seatbelt parameter's name");
      o->seatbelt_words[o->seatbelt_count++] = plain_field(L, -1, 1, "sandbox", "a seatbelt parameter's value");
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 2);
  return 0;
}
#endif

/* Reads `spawn`'s sandbox, slot 10, into `o`, and checks the options
 * against each other. Raises for a malformed or contradictory one;
 * returns 0, or the results it pushed for a start refused. */
int read_sandbox (lua_State *L, struct spawn_options *o) {
  if (!lua_istable(L, 10)) return luaL_argerror(L, 1, "sandbox: must be a table");
  /* Options a caller once had, refused rather than passed over: a child
   * started without the hold its caller asked for would run unconfined. */
  static const char *const gone[] = { "ruleset", "pledge" };
  for (size_t i = 0; i < sizeof gone / sizeof gone[0]; i++) {
    lua_pushstring(L, gone[i]);
    int given = lua_rawget(L, 10) != LUA_TNIL;
    lua_pop(L, 1);
    if (given)
      return luaL_argerror(L, 1, "sandbox: a sandbox's `ruleset` and `pledge` are gone: hold the child "
                                  "with `grants` and `promises`");
  }
  static const char *const known[] = {
    "grants", "resolved", "rlimits", "unveil", "proc", "sockets",
    "offline", "online", "relay", "user", "group", "promises", "seatbelt", "whole",
    "cgroup",
  };
  refuse_unknown_keys(L, 10, known, sizeof known / sizeof known[0], "sandbox");
  lua_pushliteral(L, "promises");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: promises must be a list");
    o->promising = 1;
    o->promise_bits = read_promises(L, lua_gettop(L), 1, "sandbox: promises");
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "sockets");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: sockets must be a list");
    if (!o->promising) return luaL_argerror(L, 1, "sandbox: sockets require promises");
    lua_Integer families = (lua_Integer)lua_rawlen(L, -1);
    for (lua_Integer i = 1; i <= families; i++) {
      lua_rawgeti(L, -1, i);
      const char *family = lua_isstring(L, -1) ? lua_tostring(L, -1) : "";
      if (strcmp(family, "unix") == 0) o->sockets |= COSMIC_SOCKETS_UNIX;
      else if (strcmp(family, "inet") == 0) o->sockets |= COSMIC_SOCKETS_INET;
      else return luaL_argerror(L, 1, "sandbox: a socket family is \"unix\" or \"inet\"");
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1);
  o->proc_only = sandbox_flag(L, "proc", "proc must be a boolean");
  lua_pushliteral(L, "cgroup");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_isinteger(L, -1)) return luaL_argerror(L, 1, "sandbox: cgroup must be a descriptor");
    lua_Integer cgroup = lua_tointeger(L, -1);
    if (cgroup < 0 || cgroup > INT_MAX) return luaL_argerror(L, 1, "sandbox: cgroup is out of range");
    cosmic_argfd(L, 1, cgroup);
    o->cgroup = (int)cgroup;
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "rlimits");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: rlimits must be a table");
    o->rlimit_count = read_rlimits(L, lua_gettop(L), 1, "sandbox: rlimits", o->rlimits);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "seatbelt");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
#if defined(__APPLE__)
    int refused = read_seatbelt(L, o);
    if (refused != 0) return refused;
#else
    return luaL_argerror(L, 1, "sandbox: seatbelt is macOS's: this system holds a child by Landlock "
                         "and seccomp");
#endif
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "grants");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: grants must be a list");
    o->granting = 1;
    lua_Integer given = (lua_Integer)lua_rawlen(L, -1);
    if (given > GRANT_MAX) return luaL_argerror(L, 1, "sandbox: too many grants");
    size_t room = (size_t)given + 1;
    char *block = lua_newuserdatauv(L, room * (sizeof(char *) + sizeof(unsigned) + PATH_MAX), 0);
    lua_replace(L, o->grants_anchor);
    o->grant_paths = (const char **)block;
    o->grant_letters = (unsigned *)(o->grant_paths + room);
    o->grant_targets = (char *)(o->grant_letters + room);
    for (size_t i = 0; i < room; i++) o->grant_targets[i * PATH_MAX] = '\0';
    o->grant_count = read_grants(L, lua_gettop(L), 1, "sandbox: grants", o->grant_paths, o->grant_letters);
  }
  lua_pop(L, 1);
  /* Landlock holds paths, and from ABI 6 a connect to an abstract unix
   * name, but not a bind and listen at one: only the filter's `socket`
   * rule keeps a child that shares the host's network namespace from
   * serving a name a host client reaches (a D-Bus or X11 impersonation). */
  if (o->granting && !o->promising)
    return luaL_argerror(L, 1, "sandbox: grants need promises: a child Landlock alone holds has no "
                         "seccomp filter, and may listen on an abstract unix name a host client "
                         "reaches; give `promises = {}` for the basics alone");
  lua_pushliteral(L, "unveil");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: unveil must be a table");
    read_unveil(L, o);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "offline");
  lua_rawget(L, 10);
  o->offline = lua_toboolean(L, -1);
  lua_pop(L, 1);
  o->online = sandbox_flag(L, "online", "online must be a boolean");
  o->whole = sandbox_flag(L, "whole", "whole must be a boolean");
  lua_pushliteral(L, "relay");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: relay must be a table");
    int error = read_relay(L, o);
    if (error != 0) return cosmic_fail(L, error);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "user");
  lua_rawget(L, 10);
  lua_pushliteral(L, "group");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -2) || !lua_isnil(L, -1)) {
    if (!lua_isinteger(L, -2) || !lua_isinteger(L, -1))
      return luaL_argerror(L, 1, "sandbox: a user and its group are integers, each with the other");
    lua_Integer user = lua_tointeger(L, -2), group = lua_tointeger(L, -1);
    if (user <= 0 || user >= (lua_Integer)UINT32_MAX || group <= 0 ||
        group >= (lua_Integer)UINT32_MAX)
      return luaL_argerror(L, 1, "sandbox: a user and its group are 1 to 4294967294");
    if (!o->unveiling && !o->proc_only)
      return luaL_argerror(L, 1, "sandbox: a user is given with unveil or proc");
    o->dropping = 1;
    o->drop_uid = (uid_t)user;
    o->drop_gid = (gid_t)group;
  }
  lua_pop(L, 2);
  if (o->idmapping && !o->dropping) return luaL_argerror(L, 1, "sandbox: a bind's idmap requires a user");
  if (o->proc_only && o->unveiling) return luaL_argerror(L, 1, "sandbox: proc and unveil exclude each other");
  if (o->tmp_exec && o->tmp_bytes == 0) return luaL_argerror(L, 1, "sandbox: unveil's tmp_exec requires tmp");
  if (o->online && o->offline) return luaL_argerror(L, 1, "sandbox: online and offline exclude each other");
  if (o->online && o->sockets != COSMIC_SOCKETS_INET)
    return luaL_argerror(L, 1, "sandbox: online needs sockets of \"inet\" alone: it is what it gives");
  if (o->sockets != 0 && !o->offline && !o->online)
    return luaL_argerror(L, 1, "sandbox: sockets require offline, the network namespace that holds them, "
                         "or online, which says nothing does");
  /* What `nest` leaves to the child's own root and pid namespace: its files, which Landlock
   * would hold but for the mounts it refuses, and its signals, which the filter lets reach
   * any pid. */
  if ((o->promise_bits & COSMIC_PROMISE_NEST) && !o->unveiling)
    return luaL_argerror(L, 1, "sandbox: the \"nest\" promise needs unveil: the root and "
                         "pid namespace of its own that hold its files and signals");
  /* A pid namespace and a procfs of its own are an unveiled child's, with no paths to bind. */
  if (o->proc_only) o->unveiling = 1;
  return 0;
}

/* Reads `spawn`'s credentials, slot 11, into `o`. Raises for
 * malformed ones, or ones a sandbox excludes. */
void read_credentials (lua_State *L, struct spawn_options *o) {
  if (!lua_istable(L, 11)) luaL_argerror(L, 1, "credentials: must be a table of user and group");
  static const char *const known[] = { "user", "group" };
  refuse_unknown_keys(L, 11, known, sizeof known / sizeof known[0], "credentials");
  lua_pushliteral(L, "user");
  lua_rawget(L, 11);
  lua_pushliteral(L, "group");
  lua_rawget(L, 11);
  if (!lua_isinteger(L, -2) || !lua_isinteger(L, -1))
    luaL_argerror(L, 1, "credentials: need integer user and group");
  lua_Integer user = lua_tointeger(L, -2), group = lua_tointeger(L, -1);
  if (user <= 0 || user >= (lua_Integer)UINT32_MAX || group <= 0 ||
      group >= (lua_Integer)UINT32_MAX)
    luaL_argerror(L, 1, "credentials: user and group are 1 to 4294967294");
  if (o->unveiling || o->offline || o->dropping)
    luaL_argerror(L, 1, "credentials: exclude sandbox unveil, offline, user and group");
  o->credentials = 1;
  o->credential_user = (uid_t)user;
  o->credential_group = (gid_t)group;
  lua_pop(L, 2);
}
