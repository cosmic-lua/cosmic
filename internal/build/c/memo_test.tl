--- What [`c.check`] keeps of a compile in a memo ([`internal.build.c.inputs`]): it is read again for a file whose inputs have not
--- changed, and never for one whose header has.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local c = require("internal.build.c")
local fanout = require("internal.build.compile_fanout")

--- The core's C and the headers it includes, which zig parses to a syntax tree, and the pinned zig, which a check starts
--- itself where it is installed.
Test.policy{
  grants = {
    { path = "bin/zig.pin", letters = "r" },
    { path = "ci/cosmic-driver.pin", letters = "r" },
    { path = "core/", letters = "r" },
    { path = "vendor/bzip2/", letters = "r" },
    { path = "vendor/cares/include/", letters = "r" },
    { path = "vendor/curl/include/", letters = "r" },
    { path = "vendor/expat/lib/", letters = "r" },
    { path = "vendor/lua/src/", letters = "r" },
    { path = "vendor/aws-lc/include/", letters = "r" },
    { path = "vendor/aws-lc/crypto/", letters = "r" },
    { path = "vendor/miniz/", letters = "r" },
    { path = "vendor/sqlite/", letters = "r" },
    { path = "vendor/xz/src/liblzma/api/", letters = "r" },
    { path = "vendor/yyjson/src/", letters = "r" },
    { path = "/cache/zig", letters = "rwxc" },
  },
  env = { "COSMIC_BOOTSTRAP", "COSMIC_ZIG" },
  requires = { "pinned_zig" },
}

local root = assert(Fs.absolute("."))

local header = [[
#include <limits.h>
#include "lauxlib.h"
]]

local broken = header .. [[
static int f(lua_State *L) {
  return (int)luaL_checkinteger(L, 1);
}
]]

local fixed = header .. [[
static int f(lua_State *L) {
  lua_Integer value = luaL_checkinteger(L, 1);
  if (value < 0 || value > INT_MAX) return luaL_error(L, "out of range");
  return (int)value;
}
]]

--- The rules the check finds in `case.c` under `tmp`, with its outcomes kept in `store`.
local function rules_found(tmp: string, store: Sqlite.Handle): {string}
  local outcome = assert(c.check(root, { "case.c" }, tmp, nil, store)[1])
  local found = outcome.findings
  assert(found ~= nil, outcome.trouble)
  local out: mut {string} = {}
  for _, f in ipairs(found) do
    out[#out + 1] = f.file .. ":" .. tostring(f.line) .. " " .. f.rule
  end
  return out
end

--- How many outcomes the store keeps. The check prepares the memo table only for a pinned toolchain, so a store with no
--- table means the check ran without one: the likely cause is a stand-in toolchain variable that leaked into the run.
local function kept(store: Sqlite.Handle): integer
  local rows, why = store:rows("SELECT count(*) FROM check_memo WHERE kind = 'c'")
  assert(rows ~= nil, tostring(why) .. ": the check kept no memo, which it does for a stand-in toolchain; " ..
      "COSMIC_BOOTSTRAP or COSMIC_ZIG is probably set in this run when it should not be (an entry point, a wrapper or a " ..
      "caller leaking it)")
  return assert(math.tointeger(assert(rows[1]):integer(1)))
end

--- Skips the test where the run's environment names a stand-in toolchain, with which a check keeps no memo.
local function need_the_pinned_toolchain()
  -- A fact of this run's environment, not of the host, so no `requires` label fits: a stand-in toolchain keeps no memo.
  for _, name in ipairs({ "COSMIC_BOOTSTRAP", "COSMIC_ZIG" }) do
    local value = Env.get(name)
    if value ~= nil and value ~= "" then
      Test.skip(name .. " is set in this run, so the check uses a stand-in toolchain and keeps no memo")
    end
  end
end

--- The tree at another path, here a link to it, is the same tree to a check run from its root, so its outcome is the
--- one kept; run from another directory, what the compiler is given names the paths, and the outcome is not shared.
local function test_a_tree_at_another_path_takes_the_outcome_kept(tmp: string)
  need_the_pinned_toolchain()
  local other = tmp .. "/other"
  assert(Fs.symlink(root, other))
  local store = assert(Sqlite.open(":memory:", { writable = true }))
  local file = "core/strnlen.c"
  local function checked(at: string, cwd: string, name: string)
    local outcome = assert(c.check(at, { name }, cwd, nil, store)[1])
    assert(outcome.findings ~= nil, outcome.trouble)
  end
  checked(root, root, file)
  local first = kept(store)
  assert(first > 0, "the check kept nothing")
  checked(other, other, file)
  assert(kept(store) == first, "the tree at another path was checked again: " .. tostring(kept(store)))
  checked(root, tmp, root .. "/" .. file)
  assert(kept(store) > first, "a check from another directory took the outcome of one from the root")
end

local function test_a_header_changed_since_the_memo_is_checked_afresh(tmp: string)
  need_the_pinned_toolchain()
  local store = assert(Sqlite.open(":memory:", { writable = true }))
  assert(Fs.write(tmp .. "/case.c", '#include "h.h"\n'))
  assert(Fs.write(tmp .. "/h.h", broken))
  local first = rules_found(tmp, store)
  assert(#first == 1, "the violation was not found: " .. table.concat(first, ","))
  -- The same inputs get the same result from the memo.
  local again = rules_found(tmp, store)
  assert(table.concat(again, ",") == table.concat(first, ","), table.concat(again, ","))
  -- A header that no longer breaks the rule must not get the result it had.
  assert(Fs.write(tmp .. "/h.h", fixed))
  local after = rules_found(tmp, store)
  assert(#after == 0, "a stale answer was served: " .. table.concat(after, ","))
  -- And the first text again gives the first result again.
  assert(Fs.write(tmp .. "/h.h", broken))
  assert(table.concat(rules_found(tmp, store), ",") == table.concat(first, ","))
  -- A row the last 8 runs did not use goes (internal/build/check_memo_test.tl), so the outcome of the fixed text, which the
  -- last run did not use, is still kept for a revert to find.
  assert(kept(store) == 2, "the outcomes of the last runs were not both kept: " .. tostring(kept(store)))
end

--- Under `warned`, a file that warns under another target's branch alone (a variable only the Linux branch reads, as in
--- #4930's core/sandbox_rules.c) fails, naming that target; without it, the dumps are of the syntax alone.
local function test_a_warning_only_another_target_makes_fails_when_warned(tmp: string)
  assert(Fs.write(tmp .. "/case.c", [[
int f(void);
int f(void) {
  int only_linux = 3;
#if defined(__linux__)
  return only_linux;
#else
  return 0;
#endif
}
]]))
  local warned = assert(c.check(root, { "case.c" }, tmp, nil, nil, nil, true)[1])
  local trouble = warned.trouble or ""
  assert(warned.findings == nil and trouble:find("^aarch64%-macos: it does not compile under the core's warnings") ~= nil and
      trouble:find("unused variable 'only_linux'", 1, true) ~= nil, trouble)
  local plain = assert(c.check(root, { "case.c" }, tmp)[1])
  assert(plain.findings ~= nil, plain.trouble)
end

--- Copies of the process that make the dumps leave the run what it would have made itself: each file's finding, in the
--- order of the files, kept in the memo; and a file clang refuses, which no copy keeps, says why.
local function test_dumps_made_in_copies_are_the_runs_own(tmp: string)
  local files: mut {string} = {}
  for index = 1, 9 do
    local name = "case" .. tostring(index) .. ".c"
    files[index] = name
    local source = if index == 9 then "int f (void) { return undeclared; }\n" elseif index % 2 == 0 then fixed else broken end
    assert(Fs.write(tmp .. "/" .. name, source))
  end
  local store = assert(Sqlite.open(":memory:", { writable = true }))
  local meminfo, ended = fanout.meminfo, fanout.ended_well
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  local outcomes = c.check(root, files, tmp, nil, store)
  fanout.meminfo = meminfo
  if fanout.ended_well == ended then
    Test.skip("no copy of the process can be forked here", "processors")
  end
  for index = 1, 8 do
    local outcome = assert(outcomes[index])
    local findings = assert(outcome.findings, outcome.trouble)
    assert(outcome.file == files[index] and #findings == (if index % 2 == 0 then 0 else 1 end),
      outcome.file .. " has " .. tostring(#findings))
  end
  assert(assert(assert(outcomes[9]).trouble):find("undeclared", 1, true) ~= nil, outcomes[9]!.trouble)
  assert(kept(store) == 8, "kept " .. tostring(kept(store)))
end
