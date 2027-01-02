#include "regex.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "guard.h"
#include "lauxlib.h"
#include "memory.h"
#include "meta.h"
#include "regex_compile.h"

#define PROGRAM_TYPE "cosmic.regex.program"

/* ---- the C interface, for SQLite's REGEXP ---- */

struct cosmic_regex {
  struct program *program;
  struct scratch *scratch;
};

struct cosmic_regex *cosmic_regex_new (const char *pattern, size_t length,
                                       const char *flags, const char **error,
                                       size_t *error_at) {
  *error = NULL;
  *error_at = 0;
  u32 bits = 0;
  if (!cosmic_regex_flags(flags, strlen(flags), &bits)) {
    *error = "the flags are i, m, s, u and x";
    return NULL;
  }
  struct compiler *c = cosmic_calloc(1, sizeof *c);
  if (c == NULL) return NULL;
  struct cosmic_regex *r = NULL;
  if (cosmic_regex_compile(c, pattern, length, bits)) {
    r = cosmic_calloc(1, sizeof *r);
    if (r != NULL) r->program = cosmic_malloc(cosmic_regex_program_bytes(c));
    if (r != NULL && r->program != NULL) {
      cosmic_regex_place_program(r->program, c);
      r->scratch = cosmic_malloc(cosmic_regex_scratch_bytes(r->program));
    }
    if (r != NULL && r->scratch != NULL) {
      cosmic_regex_place_scratch(r->scratch, r->program);
    } else {
      cosmic_regex_free(r);
      r = NULL;
    }
  } else if (!c->out_of_memory) {
    *error = c->error;
    *error_at = c->error_at;
  }
  cosmic_regex_release(c);
  return r;
}

int cosmic_regex_test (struct cosmic_regex *r, const char *text, size_t length,
                       bool (*stopped)(void *asked), void *asked) {
  struct scratch *sc = r->scratch;
  sc->stopped = stopped;
  sc->asked = asked;
  sc->halted = false;
  bool found = cosmic_regex_run(r->program, sc, (const unsigned char *)text, length, 0, 0);
  return sc->halted ? -1 : found;
}

void cosmic_regex_free (struct cosmic_regex *r) {
  if (r == NULL) return;
  cosmic_free(r->program);
  cosmic_free(r->scratch);
  cosmic_free(r);
}

/* ---- the Lua binding ---- */

/* Pushes nil, a message and the 1-based byte the message is about, or
 * raises where the compile ran out of memory. */
static int refusal (lua_State *L, const struct compiler *c) {
  if (c->out_of_memory || c->error == NULL) return luaL_error(L, "not enough memory");
  lua_pushnil(L);
  lua_pushstring(L, c->error);
  lua_pushinteger(L, (lua_Integer)c->error_at + 1);
  return 3;
}

static int regex_compile (lua_State *L) {
  size_t length, flag_length;
  const char *pattern = luaL_checklstring(L, 1, &length);
  const char *flag_text = luaL_optlstring(L, 2, "", &flag_length);
  u32 flags = 0;
  luaL_argcheck(L, cosmic_regex_flags(flag_text, flag_length, &flags), 2, "the flags are i, m, s, u and x");
  struct cosmic_guard *guard = cosmic_guard_push(L, cosmic_regex_release);
  struct compiler *c = cosmic_calloc(1, sizeof *c);
  if (c == NULL) return luaL_error(L, "not enough memory");
  guard->resource = c;
  if (!cosmic_regex_compile(c, pattern, length, flags)) return refusal(L, c);
  struct program *p = lua_newuserdatauv(L, cosmic_regex_program_bytes(c), 1);
  cosmic_regex_place_program(p, c);
  luaL_setmetatable(L, PROGRAM_TYPE);
  lua_pushinteger(L, c->ngroups);
  lua_createtable(L, 0, (int)c->nnames);
  for (size_t i = 0; i < c->nnames; i++) {
    lua_pushlstring(L, pattern + c->names[i].at, c->names[i].length);
    lua_pushinteger(L, c->names[i].index);
    lua_settable(L, -3);
  }
  return 3;
}

/* The scratch memory of the program at `index`, made at the first
 * match and kept as the program's user value, which nothing else sets
 * (cosmic gives Lua no debug.setuservalue): so the pointer the program
 * holds lives as long as it. */
static struct scratch *scratch_of (lua_State *L, int index, struct program *p) {
  if (p->scratch != NULL) return p->scratch;
  index = lua_absindex(L, index);
  struct scratch *sc = lua_newuserdatauv(L, cosmic_regex_scratch_bytes(p), 0);
  cosmic_regex_place_scratch(sc, p);
  lua_setiuservalue(L, index, 1);
  p->scratch = sc;
  return sc;
}

/* The subject and the 0-based offset to search from, of the arguments at
 * 2 (the text) and 3 (`init`: 1-based, negative counts from the end); false
 * where `init` is past the end. */
static bool subject_of (lua_State *L, const unsigned char **s, size_t *n, size_t *from) {
  *s = (const unsigned char *)luaL_checklstring(L, 2, n);
  lua_Integer init = luaL_optinteger(L, 3, 1);
  if (*n >= (size_t)INT32_MAX) luaL_error(L, "the text is 2 GiB or more");
  if (init < 0) {
    init = (lua_Integer)*n + init + 1;
    if (init < 1) init = 1;
  } else if (init == 0) {
    init = 1;
  }
  if (init > (lua_Integer)*n + 1) return false;
  *from = (size_t)init - 1;
  return true;
}

/* test(program, text, init): whether there is a match at or after byte
 * `init`. */
static int program_test (lua_State *L) {
  struct program *p = luaL_checkudata(L, 1, PROGRAM_TYPE);
  const unsigned char *s;
  size_t n, from;
  bool found = false;
  if (subject_of(L, &s, &n, &from)) {
    found = cosmic_regex_run(p, scratch_of(L, 1, p), s, n, from, 0);
  }
  lua_pushboolean(L, found);
  return 1;
}

/* The first match of `p` in `s` at or after the offset `from`, into
 * `sc->best`; false where there is none. An empty match at the offset
 * `after` (0-based; -1 for none) is passed over and the search goes on
 * from the next character, as a loop over every match must. */
static bool next_match (const struct program *p, struct scratch *sc,
                        const unsigned char *s, size_t n, size_t from, lua_Integer after) {
  for (;;) {
    if (!cosmic_regex_run(p, sc, s, n, from, sc->nslots)) return false;
    size_t start = (size_t)sc->best[0], stop = (size_t)sc->best[1];
    if (start != stop || after < 0 || (lua_Integer)start != after) return true;
    if (start >= n) return false;
    u32 skipped;
    from = start + subject_char(s + start, n - start, &skipped);
  }
}

/* Pushes the match in `sc->best` as exec returns it. */
static int push_match (lua_State *L, const struct scratch *sc) {
  u32 nslots = sc->nslots;
  lua_pushinteger(L, (lua_Integer)sc->best[0] + 1);
  lua_pushinteger(L, (lua_Integer)sc->best[1]);
  if (nslots <= 2) return 2;
  /* A list only where there are groups: a table is most of the cost of a
   * short match. */
  int32_t best[2 * (GROUP_MAX + 1)];
  /* Copied first: making the table can run a finalizer, which could
   * search with the same pattern. */
  memcpy(best, sc->best, nslots * sizeof *best);
  lua_createtable(L, (int)nslots - 2, 0);
  for (u32 k = 2; k < nslots; k += 2) {
    int32_t start = best[k], stop = best[k + 1];
    bool took = start >= 0 && stop >= start;
    lua_pushinteger(L, took ? (lua_Integer)start + 1 : 0);
    lua_rawseti(L, -2, (lua_Integer)k - 1);
    lua_pushinteger(L, took ? (lua_Integer)stop : 0);
    lua_rawseti(L, -2, (lua_Integer)k);
  }
  return 3;
}

/* exec(program, text, init, after): the first match at or after byte
 * `init`, or nil: its start and stop (1-based, the stop the last byte)
 * and, where the pattern has groups, a list of the start and stop of each
 * group (0 for both of a group that took no part). An empty match at the
 * offset `after` (0-based; -1 for none) is passed over, as next_match
 * says. */
static int program_exec (lua_State *L) {
  struct program *p = luaL_checkudata(L, 1, PROGRAM_TYPE);
  const unsigned char *s;
  size_t n, from;
  lua_Integer after = luaL_optinteger(L, 4, -1);
  if (!subject_of(L, &s, &n, &from)) {
    lua_pushnil(L);
    return 1;
  }
  struct scratch *sc = scratch_of(L, 1, p);
  if (!next_match(p, sc, s, n, from, after)) {
    lua_pushnil(L);
    return 1;
  }
  return push_match(L, sc);
}

/* The next match of an iterator each made, as exec returns it, or nil
 * after the last. Upvalues: the program, the text, the 0-based offset to
 * search from (-1 once the matches are done) and the offset where the
 * last match ended (-1 before the first). One call is one match: the
 * state stays here, not in a Lua closure around exec, which a loop over
 * thousands of short matches would pay for at each. */
static int each_next (lua_State *L) {
  lua_Integer from = lua_tointeger(L, lua_upvalueindex(3));
  if (from < 0) {
    lua_pushnil(L);
    return 1;
  }
  struct program *p = lua_touserdata(L, lua_upvalueindex(1));
  size_t n;
  const unsigned char *s = (const unsigned char *)lua_tolstring(L, lua_upvalueindex(2), &n);
  struct scratch *sc = scratch_of(L, lua_upvalueindex(1), p);
  if (!next_match(p, sc, s, n, (size_t)from, lua_tointeger(L, lua_upvalueindex(4)))) {
    lua_pushinteger(L, -1);
    lua_replace(L, lua_upvalueindex(3));
    lua_pushnil(L);
    return 1;
  }
  lua_pushinteger(L, sc->best[1]);
  lua_copy(L, -1, lua_upvalueindex(3));
  lua_replace(L, lua_upvalueindex(4));
  return push_match(L, sc);
}

/* each(program, text, init): a function that returns, at each call, the
 * next match at or after byte `init` as exec returns it, none
 * overlapping, and nil after the last; an empty match where the last one
 * ended is passed over. */
static int program_each (lua_State *L) {
  luaL_checkudata(L, 1, PROGRAM_TYPE);
  const unsigned char *s;
  size_t n, from;
  bool any = subject_of(L, &s, &n, &from);
  lua_settop(L, 2);
  lua_pushinteger(L, any ? (lua_Integer)from : -1);
  lua_pushinteger(L, -1);
  lua_pushcclosure(L, each_next, 4);
  return 1;
}

static const luaL_Reg program_methods[] = {
  {"each", program_each},
  {"exec", program_exec},
  {"test", program_test},
  {NULL, NULL},
};

static const luaL_Reg module[] = {
  {"compile", regex_compile},
  {NULL, NULL},
};

int cosmic_open_regex (lua_State *L) {
  cosmic_metatable(L, PROGRAM_TYPE, NULL, NULL, program_methods);
  luaL_newlib(L, module);
  return 1;
}
