--- Each rule over a small C file that breaks it and one that keeps it,
--- checked the way `cosmic fix` checks the core: through clang's dump.

local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local c = require("internal.build.c")
local rules = require("internal.build.c.rules")
local confine = require("internal.build.confine")
local tree = require("internal.build.c.tree")

--- The core's C and the headers it includes, which zig parses to a syntax
--- tree, and the pinned zig, which a check starts itself where it is
--- installed ([`internal.build.c`]'s `compiler`): no script and no program of the
--- host's runs. The bootstrap cosmic a check falls back to where zig is
--- not installed is internal/build/c/bootstrap_test.tl's; a sandboxed worker cannot
--- start bin/zig, which runs it, so the tests require a zig they can start
--- (`pinned_zig`), and skip where there is none, as after a seeded boot.
Test.policy{
  grants = {
    { path = "bin/zig.pin", letters = "r" },
    { path = "ci/cosmic-driver.pin", letters = "r" },
    { path = "core/", letters = "r" },
    { path = "vendor/cares/include/", letters = "r" },
    { path = "vendor/expat/lib/", letters = "r" },
    { path = "vendor/lua/src/", letters = "r" },
    { path = "vendor/aws-lc/include/", letters = "r" },
    { path = "vendor/aws-lc/crypto/", letters = "r" },
    { path = "vendor/miniz/", letters = "r" },
    { path = "vendor/sqlite/", letters = "r" },
    { path = "vendor/wuffs/release/c/", letters = "r" },
    { path = "vendor/yyjson/src/", letters = "r" },
    { path = "/cache/zig", letters = "rwxc" },
  },
  env = { "COSMIC_BOOTSTRAP", "COSMIC_ZIG" },
  requires = { "pinned_zig" },
}

local root = assert(Fs.absolute("."))

--- The one outcome [`c.check`] gives for the one file a test hands it: it
--- returns an outcome for every path it is given.
local function only_outcome(outcomes: {c.Outcome}): c.Outcome
  return Array.at(outcomes, 1)
end

--- The findings in `source`, written as `case.c` under `tmp`.
local function findings(tmp: string, source: string): {rules.Finding}
  assert(Fs.write(tmp .. "/case.c", source))
  local outcome = only_outcome(c.check(root, { "case.c" }, tmp))
  local outcome_findings = outcome.findings
  assert(outcome_findings ~= nil, outcome.trouble)
  return outcome_findings
end

--- Asserts `found` is exactly one finding of `rule`, on `line`.
local function one(found: {rules.Finding}, rule: string, line: integer)
  local said: mut {string} = {}
  for _, f in ipairs(found) do
    said[#said + 1] = tostring(f.line) .. " " .. f.rule
  end
  assert(#found == 1 and found[1].rule == rule and found[1].line == line,
    "expected " .. tostring(line) .. " " .. rule .. ", found: " .. table.concat(said, ", "))
end

local function none(found: {rules.Finding})
  local said: mut {string} = {}
  for _, f in ipairs(found) do
    said[#said + 1] = tostring(f.line) .. " " .. f.rule .. ": " .. f.message
  end
  assert(#found == 0, "expected nothing, found: " .. table.concat(said, "; "))
end

local header = [[
#include <limits.h>
#include <stdlib.h>
#include "lauxlib.h"
#include "guard.h"
#include "sqlite3.h"
]]

local function test_a_lua_integer_cast_to_int_is_found(tmp: string)
  one(findings(tmp, header .. [[
int f(lua_State *L) {
  return (int)luaL_checkinteger(L, 1);
}
]]), "narrowed-integer", 7)
end

local function test_a_cast_after_a_range_check_is_not(tmp: string)
  none(findings(tmp, header .. [[
int f(lua_State *L) {
  lua_Integer value = luaL_checkinteger(L, 1);
  if (value < 0 || value > INT_MAX) return luaL_error(L, "out of range");
  return (int)value;
}
]]))
end

--- luaL_tolstring pushes its string above the open buffer, and
--- luaL_addstring then writes over it.
local function test_a_buffer_call_above_a_pushed_value_is_found(tmp: string)
  one(findings(tmp, header .. [[
int f(lua_State *L) {
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  luaL_addstring(&b, luaL_tolstring(L, 1, NULL));
  luaL_pushresult(&b);
  return 1;
}
]]), "above-buffer", 9)
end

local function test_luaL_addvalue_is_the_call_that_may_find_one(tmp: string)
  none(findings(tmp, header .. [[
int f(lua_State *L) {
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  luaL_tolstring(L, 1, NULL);
  luaL_addvalue(&b);
  luaL_addchar(&b, '\n');
  luaL_pushresult(&b);
  return 1;
}
]]))
end

local function test_memory_held_across_a_raise_is_found(tmp: string)
  one(findings(tmp, header .. [[
int f(lua_State *L) {
  char *p = malloc(8);
  if (p == NULL) return luaL_error(L, "no memory");
  lua_pushstring(L, "allocates");
  free(p);
  return 1;
}
]]), "held-across-raise", 9)
end

--- A descriptor `fcntl` duplicates, and a pipe's two ends, are held as `open`'s are; `fcntl`'s other commands
--- take nothing, and closing an end of the pipe releases the pair.
local function test_a_duplicated_descriptor_or_pipe_held_across_a_raise_is_found(tmp: string)
  local fd_header = header .. "#include <fcntl.h>\n#include <unistd.h>\n"
  one(findings(tmp, fd_header .. [[
int f(lua_State *L, int fd) {
  int copy = fcntl(fd, F_DUPFD_CLOEXEC, 3);
  if (copy < 0) return 0;
  lua_pushstring(L, "allocates");
  close(copy);
  return 1;
}
]]), "held-across-raise", 11)
  one(findings(tmp, fd_header .. [[
int f(lua_State *L) {
  int ends[2];
  if (pipe(ends) != 0) return 0;
  lua_pushstring(L, "allocates");
  close(ends[0]);
  close(ends[1]);
  return 1;
}
]]), "held-across-raise", 11)
  -- Freeing an element of a held list is not freeing the list.
  one(findings(tmp, fd_header .. [[
int f(lua_State *L) {
  char **list = calloc(2, sizeof *list);
  if (list == NULL) return 0;
  free(list[0]);
  lua_pushstring(L, "allocates");
  free(list);
  return 1;
}
]]), "held-across-raise", 12)
  none(findings(tmp, fd_header .. [[
int flags(lua_State *L, int fd) {
  int got = fcntl(fd, F_GETFL);
  lua_pushinteger(L, got);
  lua_pushstring(L, "allocates");
  return 2;
}

int compared(lua_State *L) {
  int ends[2];
  if (0 != pipe(ends)) return luaL_error(L, "a failed pipe opens no end");
  close(ends[1]);
  close(ends[0]);
  return 0;
}

int closed(lua_State *L) {
  int ends[2];
  if (pipe(ends) != 0) return luaL_error(L, "a failed pipe opens no end");
  close(ends[0]);
  close(ends[1]);
  lua_pushstring(L, "allocates");
  return 1;
}
]]))
end

--- Clang accepts `$` in an identifier; a function named with one was once
--- skipped by every function-level rule.
local function test_a_dollar_named_function_is_checked_under_its_whole_name(tmp: string)
  local held = findings(tmp, header .. [[
int f$(lua_State *L) {
  char *p = malloc(8);
  lua_pushstring(L, "allocates");
  free(p);
  return 1;
}
]])
  one(held, "held-across-raise", 8)
  for _, f in ipairs(held) do
    assert(f.within == "f$", f.within)
  end
  local narrowed = findings(tmp, header .. [[
int $g(lua_State *L) {
  return (int)luaL_checkinteger(L, 1);
}
]])
  one(narrowed, "narrowed-integer", 7)
  for _, f in ipairs(narrowed) do
    assert(f.within == "$g", f.within)
  end
end

--- A defined function whose name is not read is trouble naming its place,
--- not a function the rules pass over. C cannot spell one, so the dump is
--- written out.
local function test_a_defined_function_with_no_name_is_trouble()
  local decls = tree.parse(table.concat({
    "TranslationUnitDecl 0x1 <<invalid sloc>> <invalid sloc>",
    "|-FunctionDecl 0x3 <core/a.c:4:1, line:7:1> line:4:12 'int (lua_State *)' static",
    "| `-CompoundStmt 0x5 <col:28, line:7:1>",
    "`-FunctionDecl 0x6 <line:9:1, col:20> col:5 g 'int (void)'",
  }, "\n"))
  local trouble = assert(rules.unreadable(decls))
  assert(trouble:find("core/a.c:4", 1, true) ~= nil, trouble)
  -- A name that is read, and a declaration with no body, are not trouble.
  local named = tree.parse(table.concat({
    "TranslationUnitDecl 0x1 <<invalid sloc>> <invalid sloc>",
    "|-FunctionDecl 0x6 <core/a.c:9:1, line:11:1> line:9:5 $g 'int (void)'",
    "| `-CompoundStmt 0x7 <col:14, line:11:1>",
    "`-FunctionDecl 0x8 <line:13:1, col:20> col:5 h 'int (void)'",
  }, "\n"))
  assert(rules.unreadable(named) == nil)
end

local function test_memory_released_first_or_guarded_is_not(tmp: string)
  none(findings(tmp, header .. [[
int released(lua_State *L) {
  char *p = malloc(8);
  if (p == NULL) return luaL_error(L, "no memory");
  free(p);
  lua_pushstring(L, "allocates");
  return 1;
}

int guarded(lua_State *L) {
  struct cosmic_guard *guard = cosmic_guard_push(L, free);
  char *p = malloc(8);
  if (p == NULL) return luaL_error(L, "no memory");
  guard->resource = p;
  lua_pushstring(L, "allocates");
  return 1;
}

int quiet(lua_State *L) {
  char *p = malloc(8);
  if (p == NULL) return 0;
  lua_pushinteger(L, lua_gettop(L));
  free(p);
  return 1;
}
]]))
end

--- A branch that returns leaves what it released behind it: the raise
--- after it is still made holding the memory.
local function test_a_release_on_a_returning_branch_does_not_count(tmp: string)
  one(findings(tmp, header .. [[
int f(lua_State *L, int bad) {
  char *p = malloc(8);
  if (p == NULL) return 0;
  if (bad) {
    free(p);
    return 0;
  }
  lua_pushstring(L, "allocates");
  free(p);
  return 1;
}
]]), "held-across-raise", 13)
end

--- SQLite leaves a statement it failed to prepare NULL, so the failure's
--- message holds nothing; a connection it failed to open is still open.
local function test_a_failed_prepare_holds_no_statement(tmp: string)
  none(findings(tmp, header .. [[
int f(lua_State *L, sqlite3 *db) {
  sqlite3_stmt *stmt = NULL;
  int rc = sqlite3_prepare_v2(db, "SELECT 1", -1, &stmt, NULL);
  if (rc != SQLITE_OK) {
    lua_pushstring(L, sqlite3_errmsg(db));
    return 1;
  }
  sqlite3_finalize(stmt);
  return 0;
}
]]))
  one(findings(tmp, header .. [[
int f(lua_State *L) {
  sqlite3 *db = NULL;
  int rc = sqlite3_open_v2("x.db", &db, SQLITE_OPEN_READONLY, NULL);
  if (rc != SQLITE_OK) {
    lua_pushstring(L, sqlite3_errmsg(db));
    sqlite3_close_v2(db);
    return 1;
  }
  sqlite3_close_v2(db);
  return 0;
}
]]), "held-across-raise", 10)
end

--- A helper of the file's own that frees what it is handed releases it.
local function test_a_releasing_helper_releases(tmp: string)
  none(findings(tmp, header .. [[
static void drop(char *p) { free(p); }

int f(lua_State *L) {
  char *p = malloc(8);
  if (p == NULL) return 0;
  drop(p);
  lua_pushstring(L, "allocates");
  return 1;
}
]]))
end

local function test_c_clang_cannot_read_is_refused(tmp: string)
  assert(Fs.write(tmp .. "/case.c", "int f(void) { return undeclared; }\n"))
  local outcome = only_outcome(c.check(root, { "case.c" }, tmp))
  assert(outcome.findings == nil)
  assert(assert(outcome.trouble):find("undeclared", 1, true) ~= nil, outcome.trouble)
end

--- A pointer into a string counted from the top is good only while the
--- string is on the stack.
local function test_a_string_read_after_its_pop_is_found(tmp: string)
  one(findings(tmp, header .. [[
#include <string.h>
int f(lua_State *L) {
  const char *s = lua_tostring(L, -1);
  lua_pop(L, 1);
  return (int)strlen(s);
}
]]), "string-after-pop", 10)
  one(findings(tmp, header .. [[
#include <string.h>
int f(lua_State *L) {
  const char *s = luaL_tolstring(L, 1, NULL);
  lua_setfield(L, 2, "x");
  return s[0];
}
]]), "string-after-pop", 10)
end

local function test_a_string_still_on_the_stack_is_not(tmp: string)
  none(findings(tmp, header .. [[
#include <string.h>
static int copied(lua_State *L, char *out) {
  const char *s = lua_tostring(L, -1);
  memcpy(out, s, 4);
  lua_pop(L, 1);
  return 0;
}

int below(lua_State *L) {
  const char *s = lua_tostring(L, -1);
  lua_pushinteger(L, 1);
  lua_pop(L, 1);
  return s[0];
}

int argument(lua_State *L) {
  const char *s = luaL_checkstring(L, 1);
  lua_pushinteger(L, 1);
  lua_pop(L, 2);
  return s[0];
}
]]))
end

--- A binding returns what core/syscalls.h declares it does, and a
--- fallible one fails in three values.
local function test_a_binding_returning_another_shape_is_found(tmp: string)
  local found = findings(tmp, header .. [[
#include "syscalls.h"
#include "fail.h"
COSMIC_SYSCALL(getpid, 0) {
  lua_pushinteger(L, 1);
  lua_pushinteger(L, 2);
  return 2;
}

COSMIC_SYSCALL(open, 3) {
  if (lua_gettop(L) == 0) return cosmic_fail(L, EINVAL);
  lua_pushnil(L);
  lua_pushliteral(L, "no");
  return 2;
}
]])
  assert(#found == 2 and found[1].rule == "returned-shape" and found[1].line == 11 and
      found[2].rule == "returned-shape" and found[2].line == 18,
    "expected two returned-shape findings, found " .. tostring(#found))
end

--- The findings of `rule` alone among `found`.
local function only(found: {rules.Finding}, rule: string): {rules.Finding}
  local out: mut {rules.Finding} = {}
  for _, f in ipairs(found) do
    if f.rule == rule then out[#out + 1] = f end
  end
  return out
end

--- An effect fails with false and a value with nil: execve is declared
--- `boolean` in core/syscalls.h, entropy `string|nil`.
local function test_a_failure_in_the_other_shape_is_found(tmp: string)
  local found = findings(tmp, header .. [[
#include "syscalls.h"
#include "fail.h"
COSMIC_SYSCALL(execve, 3) {
  return cosmic_fail(L, ENOENT);
}

COSMIC_SYSCALL(entropy, 1) {
  if (lua_gettop(L) == 0) return cosmic_fail_effect(L, EINVAL);
  return cosmic_ok(L);
}
]])
  local said: mut {string} = {}
  for _, f in ipairs(found) do
    said[#said + 1] = tostring(f.line) .. " " .. f.rule
  end
  assert(#found == 3 and found[1].rule == "failure-shape" and found[1].line == 9 and
      found[2].line == 13 and found[3].line == 14,
    "expected three failure-shape findings, found: " .. table.concat(said, ", "))
end

--- A binding declared in core/process.h, not core/syscalls.h, is held
--- to its declaration the same way: subreaper is an effect.
local function test_a_process_binding_is_held_to_its_declaration(tmp: string)
  one(findings(tmp, header .. [[
#include "process.h"
#include "fail.h"
COSMIC_SYSCALL(subreaper, 0) {
  return cosmic_fail(L, ENOSYS);
}
]]), "failure-shape", 9)
end

--- A helper of the file that fails in one shape carries it: a wrapper,
--- or a wrapper of one, is seen through.
local function test_a_failure_through_a_helper_is_found(tmp: string)
  local found = findings(tmp, header .. [[
#include "syscalls.h"
#include "fail.h"
static int bad (lua_State *L, int e) { return cosmic_fail(L, e); }
static int worse (lua_State *L, int e) { return bad(L, e); }

COSMIC_SYSCALL(execve, 3) {
  if (lua_gettop(L) == 0) return bad(L, EINVAL);
  return worse(L, ENOENT);
}
]])
  local said: mut {string} = {}
  for _, f in ipairs(found) do
    said[#said + 1] = tostring(f.line) .. " " .. f.rule
  end
  assert(#found == 2 and found[1].rule == "failure-shape" and found[1].line == 12 and
      found[2].line == 13, "found: " .. table.concat(said, ", "))
end

local function test_a_failure_in_its_own_shape_is_not(tmp: string)
  none(findings(tmp, header .. [[
#include "syscalls.h"
#include "fail.h"
static int good (lua_State *L, int e) { return cosmic_fail_effect(L, e); }

COSMIC_SYSCALL(execve, 3) {
  if (lua_gettop(L) == 0) return good(L, EINVAL);
  return cosmic_fail_effect(L, ENOENT);
}

COSMIC_SYSCALL(entropy, 1) {
  if (lua_gettop(L) == 0) return cosmic_fail(L, EINVAL);
  lua_pushliteral(L, "bytes");
  return 1;
}
]]))
end

--- A binding declared to take a descriptor takes it through core/check.h's
--- refusal of the artifact's retained descriptor: read takes one bare,
--- dup2 checks its first and not its second, and a local named for a
--- descriptor is found wherever it is taken bare.
local function test_a_descriptor_taken_bare_is_found(tmp: string)
  local found = only(findings(tmp, header .. [[
#include "syscalls.h"
#include "check.h"
#include "fail.h"
COSMIC_SYSCALL(read, 2) {
  int fd = cosmic_checkint(L, 1);
  lua_pushinteger(L, fd);
  return 1;
}

COSMIC_SYSCALL(dup2, 2) {
  int from = cosmic_checkfd(L, 1);
  int to = cosmic_checkint(L, 2);
  return from == to ? cosmic_ok(L) : cosmic_fail_effect(L, EBADF);
}

static int helper (lua_State *L) {
  int dir_fd = cosmic_optint(L, 1, -1);
  int dirfd;
  dirfd = cosmic_checkint(L, 2);
  lua_pushinteger(L, dir_fd + dirfd);
  return 1;
}
]]), "descriptor-argument")
  local said: mut {string} = {}
  for _, f in ipairs(found) do
    said[#said + 1] = tostring(f.line) .. " " .. f.within
  end
  assert(#found == 5 and found[1].line == 9 and found[1].within == "cosmic_sys_read" and
      found[2].line == 10 and found[3].line == 15 and found[3].within == "cosmic_sys_dup2" and
      found[4].line == 22 and found[4].within == "helper" and
      found[5].line == 24 and found[5].within == "helper",
    "found: " .. table.concat(said, ", "))
end

--- A descriptor taken through a check, directly or through a helper of
--- the file handed its position, or out of a table through
--- `cosmic_argfd`, is not found.
local function test_a_descriptor_taken_through_a_check_is_not(tmp: string)
  none(only(findings(tmp, header .. [[
#include "syscalls.h"
#include "check.h"
#include "fail.h"
static int stream (lua_State *L, int arg) {
  lua_Integer value = luaL_checkinteger(L, arg);
  cosmic_argfd(L, arg, value);
  return value > INT_MAX ? -1 : (int)value;
}

COSMIC_SYSCALL(dup2, 2) {
  int fd = cosmic_checkfd(L, 1);
  int to = stream(L, 2);
  return fd == to ? cosmic_ok(L) : cosmic_fail_effect(L, EBADF);
}

COSMIC_SYSCALL(fstat, 1) {
  lua_pushinteger(L, cosmic_checkfd(L, 1));
  return 1;
}
]]), "descriptor-argument"))
end

--- `case.c`'s functions, declared in `case.h`.
local function declared_in_header(tmp: string, declarations: string, source: string):
    {rules.Finding}
  assert(Fs.write(tmp .. "/case.h", declarations))
  return findings(tmp, header .. '#include "case.h"\n' .. source)
end

--- A header's function returning only 0 or 1 -- itself, through a
--- helper of its file, or through a local given only truths -- is a
--- pass or a fail.
local function test_an_int_that_is_a_pass_or_a_fail_is_found(tmp: string)
  local decls = "int literal (int x);\nint helped (int x);\nint held (int x);\n"
  local found = only(declared_in_header(tmp, decls, [[
int literal (int x) {
  if (x < 0) return 0;
  return 1;
}

static int reject (void) { return 0; }

int helped (int x) {
  if (x < 0) return reject();
  return x > 3;
}

int held (int x) {
  int fits = x > 0 && x < 9;
  return fits;
}
]]), "pass-fail-int")
  local said: mut {string} = {}
  for _, f in ipairs(found) do
    said[#said + 1] = tostring(f.line) .. " " .. f.within
  end
  assert(#found == 3 and found[1].line == 7 and found[2].line == 14 and
      found[3].line == 19, "found: " .. table.concat(said, ", "))
end

--- A status is not a truth, nor is a function no header declares, nor
--- one that already returns bool.
local function test_a_status_or_a_bool_is_not(tmp: string)
  local decls = "#include <stdbool.h>\nint status (int x);\nbool truth (int x);\n" ..
    "int fetched (int x);\n"
  none(only(declared_in_header(tmp, decls, [[
int fetch (int *out);

int fetched (int x) {
  int status = 0;
  if (!fetch(&status)) return 0;
  return status;
}

int status (int x) {
  if (x < 0) return -1;
  if (x == 0) return 0;
  return 1;
}

bool truth (int x) {
  return x > 0;
}

static int local_truth (int x) {
  return x > 0;
}

int unused (void) { return local_truth(1) ? 3 : 4; }
]]), "pass-fail-int"))
end

local function test_a_function_returning_one_constant_is_found(tmp: string)
  one(findings(tmp, header .. [[
int install (int *slot, int x) {
  if (x) {
    *slot = x;
    return 0;
  }
  return 0;
}
]]), "constant-return", 6)
end

--- A file's own helper, `main`, and a count of values left on the
--- stack are not flagged: the helper's constant is its file's business,
--- `main`'s is the exit status, and a count is how many values it leaves.
local function test_a_constant_that_says_something_is_not(tmp: string)
  none(findings(tmp, header .. [[
int push_three (lua_State *L, int e) {
  lua_pushinteger(L, e);
  lua_pushinteger(L, e);
  lua_pushinteger(L, e);
  return 3;
}

static int helper (void) { return 0; }

int main (void) { return helper(); }

int count (lua_State *L) {
  lua_pushinteger(L, 1);
  return 1;
}
]]))
end

local function test_a_binding_returning_true_alone_is_found(tmp: string)
  one(findings(tmp, header .. [[
#include "fail.h"
static int close_it (lua_State *L) {
  if (lua_gettop(L) == 0) return luaL_error(L, "nothing to close");
  if (lua_gettop(L) > 1) {
    lua_pushboolean(L, 1);
    return 1;
  }
  return cosmic_ok(L);
}
]]), "true-alone", 7)
end

local function test_a_binding_that_answers_something_is_not(tmp: string)
  none(findings(tmp, header .. [[
static int status (lua_State *L) {
  if (lua_gettop(L) == 0) {
    lua_pushboolean(L, 0);
    return 1;
  }
  lua_pushboolean(L, 1);
  return 1;
}

static int close_it (lua_State *L) {
  lua_settop(L, 0);
  return 0;
}
]]))
end

--- The findings of checking `files`, each written under `tmp` from its
--- source, together.
local function checked(tmp: string, sources: {string: string}, files: {string}):
    {rules.Finding}
  for name, source in pairs(sources) do
    assert(Fs.write(tmp .. "/" .. name, source))
  end
  local out: mut {rules.Finding} = {}
  for _, outcome in ipairs(c.check(root, files, tmp)) do
    local outcome_findings = outcome.findings
    assert(outcome_findings ~= nil, outcome.trouble)
    for _, f in ipairs(outcome_findings) do
      out[#out + 1] = f
    end
  end
  return out
end

local two_files: {string: string} = {
  ["shared.h"] = "int mine (int x);\nint ours (int x);\n",
  ["a.c"] = [[
#include "shared.h"
int mine (int x) { return x + 2; }
int ours (int x) { return mine(x) * 3; }
static int hidden (int x) { return x - 2; }
int used (void) { return hidden(1); }
]],
  ["b.c"] = [[
#include "shared.h"
int total (void) { return ours(1) + 5; }
]],
}

--- A function its header shares but only its own file refers to is
--- that file's own; one another file calls is shared.
local function test_a_shared_function_only_its_file_uses_is_found(tmp: string)
  local found = only(checked(tmp, two_files, { "a.c", "b.c" }), "single-file")
  one(found, "single-file", 1)
  -- `one` asserted exactly one finding.
  local finding = Array.at(found, 1)
  assert(finding.file == "shared.h" and finding.within == "mine",
    finding.file .. " " .. finding.within)
end

--- A function that only another target's code calls from another file is shared, and one that only another target's code
--- defines is its file's own, found under that target.
local function test_sharing_is_judged_over_every_target(tmp: string)
  local found = only(checked(tmp, {
    ["shared.h"] = "int called (int x);\n#ifdef __APPLE__\nint alone (int x);\n#endif\n",
    ["a.c"] = [[
#include "shared.h"
int called (int x) { return x + 2; }
#ifdef __APPLE__
int alone (int x) { return x * 3; }
#endif
]],
    ["b.c"] = [[
#include "shared.h"
int total (void);
int total (void) {
#ifdef __APPLE__
  return called(1);
#else
  return 5;
#endif
}
]],
  }, { "a.c", "b.c" }), "single-file")
  one(found, "single-file", 3)
  local finding = Array.at(found, 1)
  assert(finding.within == "alone", finding.within)
  assert(table.concat(assert(finding.variants), " ") == "aarch64-macos", table.concat(assert(finding.variants), " "))
end

--- Two files that each define a function for a target of its own, and call it there, do not share it: it is each one's
--- own, and a call to the one is no use of the other.
local function test_a_function_two_targets_define_is_each_files_own(tmp: string)
  local function defining(condition: string): string
    return "#include \"shared.h\"\n#if " .. condition .. "\nint apart (int x) { return x + 2; }\n" ..
      "int uses (void) { return apart(1); }\n#endif\n"
  end
  local sources: mut {string: string} = {
    ["shared.h"] = "int apart (int x);\n",
    ["linux.c"] = defining("defined(__linux__)"),
    ["mac.c"] = defining("defined(__APPLE__)"),
  }
  local found = only(checked(tmp, sources, { "linux.c", "mac.c" }), "single-file")
  -- One line of the header, told once.
  one(found, "single-file", 1)
  assert(Array.at(found, 1).message:find("used only by linux.c", 1, true) ~= nil, Array.at(found, 1).message)
  -- A third file that needs the one target's keeps the declaration in the header.
  sources["third.c"] = "#include \"shared.h\"\n#ifdef __APPLE__\nint third (void) { return apart(2); }\n#endif\n"
  none(only(checked(tmp, sources, { "linux.c", "mac.c", "third.c" }), "single-file"))
end

--- The C the Wuffs compiler made, in a `_wuffs.h`, belongs to the one file that includes it, and no function of it is
--- said to be shared.
local function test_the_c_of_a_wuffs_parser_is_its_files_own(tmp: string)
  local made: {string: string} = {
    ["some_wuffs.h"] = "int made (int n);\nint made (int n) { return n + 1; }\n",
    ["some.c"] = "#include \"some_wuffs.h\"\nint some (void) { return made(2); }\n",
  }
  none(only(checked(tmp, made, { "some.c" }), "single-file"))
end

--- With one file of two checked, what the other refers to is not
--- known, and nothing is said.
local function test_a_partial_check_says_nothing_of_sharing(tmp: string)
  none(only(checked(tmp, two_files, { "a.c" }), "single-file"))
end

--- A syntax tree larger than what is read of one is refused, not
--- checked from wherever the kept part begins.
local function test_a_tree_larger_than_the_limit_is_refused(tmp: string)
  assert(Fs.write(tmp .. "/case.c", header .. "int f(void) { return 0; }\n"))
  local outcome = only_outcome(c.check(root, { "case.c" }, tmp, 4096))
  assert(outcome.findings == nil, "a cut tree was checked")
  assert(assert(outcome.trouble):find("larger than 4096", 1, true) ~= nil, outcome.trouble)
end

--- A file that could not be read leaves what it refers to unknown, so
--- nothing is said of sharing.
local function test_an_unreadable_file_says_nothing_of_sharing(tmp: string)
  local sources: mut {string: string} = {}
  for name, source in pairs(two_files) do
    sources[name] = source
  end
  sources["b.c"] = "int total (void) { return undeclared; }\n"
  for name, source in pairs(sources) do
    assert(Fs.write(tmp .. "/" .. name, source))
  end
  local outcomes = c.check(root, { "a.c", "b.c" }, tmp)
  assert(Array.at(outcomes, 2).findings == nil, "b.c was read")
  none(only(assert(Array.at(outcomes, 1).findings), "single-file"))
  -- Nor where only another target's code cannot be read.
  assert(Fs.write(tmp .. "/b.c", "#ifdef __APPLE__\nint total (void) { return undeclared; }\n#endif\n"))
  outcomes = c.check(root, { "a.c", "b.c" }, tmp)
  assert(assert(Array.at(outcomes, 2).trouble):find("aarch64-macos", 1, true) ~= nil, Array.at(outcomes, 2).trouble)
  none(only(assert(Array.at(outcomes, 1).findings), "single-file"))
end

--- A compiler reads nothing it was not given: a header named by a path
--- of the tree that neither this module declares nor the check gives
--- its compilers -- AGENTS.md, in every checkout -- is not found, held
--- by the worker's sandbox or, in a worker that runs in none, by the
--- root of its own the check confines it to.
local function test_a_compiler_reads_no_path_it_was_not_given(tmp: string)
  assert(Fs.write(tmp .. "/case.c", '#include "' .. root .. '/AGENTS.md"\n'))
  -- A sandboxed worker, which has the tree at /tree
  -- (internal.build.test_sandbox's `tree`) and not AGENTS.md there, holds its
  -- compiler to that; an unsandboxed one's is confined in a root of its
  -- own, where the kernel gives one.
  local sandboxed = root == "/tree"
  local outcome = only_outcome(c.check(root, { "case.c" }, tmp))
  local trouble = outcome.trouble
  -- Read, it is no C, and the compiler reports an error on a line of it.
  local was_read = trouble ~= nil and trouble:find("AGENTS%.md:%d+:%d+: ") ~= nil
  -- Asked of the host here, not of what decided to hold the compiler: a host that has all a policy needs holds it.
  local abi, _ = confine.landlock_abi()
  local holds = false
  if abi ~= nil then -- Linux: the probe of user namespaces raises elsewhere.
    local userns, _ = confine.userns_available()
    holds = userns and confine.own_proc_given() and (sys.getuid() ~= 0 or confine.may_map_ids())
  end
  if not sandboxed and was_read and not holds then
    Test.skip("a compiler ran unconfined, and read " .. root .. "/AGENTS.md", "nest")
    return
  end
  assert(outcome.findings == nil, "the header was read")
  assert(assert(outcome.trouble):find("AGENTS.md' file not found", 1, true), outcome.trouble)
end

--- A compiler writes every cache it keeps in the check's own directory,
--- the cores its bootstrap cosmic's launcher extracts among them: the
--- host's cores, which a confined compiler could only read, fail a check
--- where they hold no core yet. The rest of its environment is kept.
local function test_a_compiler_keeps_its_caches_and_cores_in_the_checks_own_directory()
  local env = c.own_caches({ PATH = "/bin", COSMIC_PORTABLE_CACHE = "/host/cores",
    COSMIC_ZIG_CACHE = "/host/zig" }, "/deps")
  assert(env["COSMIC_PORTABLE_CACHE"] == "/deps/cores", tostring(env["COSMIC_PORTABLE_CACHE"]))
  assert(env["COSMIC_ZIG_CACHE"] == "/deps/zig-project", tostring(env["COSMIC_ZIG_CACHE"]))
  assert(env["COSMIC_ZIG_GLOBAL_CACHE"] == "/deps/zig-global", tostring(env["COSMIC_ZIG_GLOBAL_CACHE"]))
  assert(env["PATH"] == "/bin", tostring(env["PATH"]))
end

--- A violation under a guard of one target or of the checked core is
--- found there, with the variants it was found under named.
local function guarded(tmp: string, condition: string): c.Outcome
  assert(Fs.write(tmp .. "/case.c", '#include "lauxlib.h"\n#if ' .. condition ..
      '\nint f(lua_State *L) { return (int)luaL_checkinteger(L, 1); }\n#endif\n'))
  return only_outcome(c.check(root, { "case.c" }, tmp))
end

local function test_a_violation_under_each_target_is_found(tmp: string)
  for condition, variant in pairs({
      ["1"] = "x86_64-linux-musl",
      ["defined(__APPLE__)"] = "aarch64-macos",
      ["defined(__aarch64__) && defined(__linux__)"] = "aarch64-linux-musl",
      ["defined(COSMIC_CHECKED)"] = "x86_64-linux-musl checked",
  }) do
    local outcome = guarded(tmp, condition)
    local outcome_findings = outcome.findings
    assert(outcome_findings ~= nil, outcome.trouble)
    local found = only(outcome_findings, "narrowed-integer")
    assert(#found == 1, condition .. ": " .. tostring(#found) .. " findings")
    local named = table.concat(assert(found[1].variants), ",")
    assert(named:find(variant, 1, true), condition .. " was found under " .. named)
  end
end

--- Code no variant sees is checked once; a header's guard counts for the
--- file that includes it.
local function test_a_file_no_guard_reaches_is_checked_once(tmp: string)
  assert(Fs.write(tmp .. "/case.c", "int total(void) { return 1; }\n"))
  local variants = assert(only_outcome(c.check(root, { "case.c" }, tmp)).variants)
  assert(#variants == 1, table.concat(variants, ","))
  assert(Fs.write(tmp .. "/guard.h", "#ifdef __APPLE__\n#endif\n"))
  assert(Fs.write(tmp .. "/case.c", '#include "guard.h"\nint total(void) { return 1; }\n'))
  variants = assert(only_outcome(c.check(root, { "case.c" }, tmp)).variants)
  assert(#variants == #c.variants - 1, table.concat(variants, ","))
  assert(Fs.write(tmp .. "/guard.h", "#ifdef COSMIC_CHECKED\n#endif\n"))
  variants = assert(only_outcome(c.check(root, { "case.c" }, tmp)).variants)
  assert(variants[#variants] == Array.at(c.variants, #c.variants).name, table.concat(variants, ","))
  assert(#variants == 2, table.concat(variants, ","))
end

--- A target that cannot compile the file fails it, naming the target.
local function test_a_variant_that_cannot_compile_a_file_is_named(tmp: string)
  assert(Fs.write(tmp .. "/case.c",
    "#ifdef __APPLE__\nint broken = ;\n#endif\nint total(void) { return 1; }\n"))
  local outcome = only_outcome(c.check(root, { "case.c" }, tmp))
  assert(outcome.findings == nil)
  assert(assert(outcome.trouble):find("aarch64-macos: ", 1, true), outcome.trouble)
end
