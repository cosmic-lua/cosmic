--- The harness's digest ([`internal.build.test_key`]'s `harness`: what every worker
--- loads, the sandbox's maker and the code that makes and reads a key, a
--- digest per module of its bytecode stripped of debug information) is in
--- every key ([`test_key.harness_part`]), so an edit to the harness that
--- changes what it does runs every test again with no word from anyone,
--- and one that cannot (a comment, a blank line, a line number) runs none.
--- What stays by hand is `epoch` and `retired` (internal/build/harness_epoch.tl),
--- held here to the form they keep, and the rule the harness's modules
--- are held to: the digests hold all the harness runs, every module of
--- the tree the modules it runs require.

local Codec = require("cosmic.codec")
local Rand = require("cosmic.rand")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local harness_epoch = require("internal.build.harness_epoch")
local test_key = require("internal.build.test_key")
local support = require("internal.build.test_support_fixture")
local LibraryNames = require("internal.cosmic.library_names")

--- The harness is read from the projection, in the tree's build
--- directory (`o/cosmic.db`, as a grant names it): its modules
--- are the tree's, most of them outside this module's closure, and so
--- is the `imports` table `key_code`'s closure is walked by. Declared
--- `store`, the key holds the projection by its contents, so every
--- edit to the tree runs this again, an edit to the harness among
--- them, and so does a compiler that makes other bytecode of it; it
--- is this module alone that pays that.
---
--- `timeout`: the test that swaps each of the harness's 50-odd modules in
--- turn asks for the harness's digests once per module, which digests each
--- module again: 4 s in all on an idle host's release core. The limit is
--- for CI's native suites, which give a test 10 s
--- (ci/orchestration.tl) on a runner loaded with the whole suite.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } }, timeout = 60 }

local projection = build_paths.resolve(".").projection

--- The count and token of `epoch` (internal/build/harness_epoch.tl) when it
--- has the form the file keeps, a count, a dash and 8 lower-case hex
--- digits ("N-xxxxxxxx"), or nil where it has another.
local function epoch_parts(epoch: string): integer?, string?
  local count, token = epoch:match("^(%d+)%-(%x%x%x%x%x%x%x%x)$")
  if count == nil or token == nil or token:find("%u") ~= nil then return nil, nil end
  return math.tointeger(tonumber(count)), token
end

--- The two edits of a bump from `epoch` and `retired`: the line to set
--- `epoch`'s to, with a token drawn from the system's entropy, and the
--- line to append to `retired`, nil where there is none to retire -- a
--- bare count, set on a conflict, whose token the merge retired
--- already. The count is one past `retired`, as it will be after the
--- append, so two bumps from one value -- on two branches -- append
--- the same line, which merges, and set their `epoch` lines apart,
--- which conflict.
local function bump(epoch: string, retired: {string}): string, string?
  local _, token = epoch_parts(epoch)
  local retire: string? = nil
  if token ~= nil and not support.holds(retired, token) then retire = token end
  local count = #retired + (if retire ~= nil then 1 else 0 end) + 1
  local line = string.format("harness_epoch.epoch = %q",
    string.format("%d-%s", count, Codec.hex((assert(Rand.entropy(4))))))
  return line, if retire ~= nil then string.format("  %q,", retire) else nil end
end

--- The words that tell how to bump `epoch`, with the two edits to paste.
local function how_to_bump(epoch: string, retired: {string}): string
  local line, append = bump(epoch, retired)
  return "To bump it, set the `epoch` line to\n" .. line .. "\nkeeping its comment" ..
    (if append ~= nil then ", and append this line to `retired`:\n" .. append else
      "; append nothing to `retired`: `epoch` has no token of its own to retire" end) ..
    "\nThe token is drawn fresh here: never copy one from another branch."
end

--- Nil where `epoch` and `retired` are as internal/build/harness_epoch.tl keeps
--- them, or what is wrong: `epoch` is a count and a token, the token is
--- not retired, and the count is one past how many are; `retired`
--- holds no token twice. So a bump that moves the count alone fails,
--- whether or not it retires the token it keeps.
---
--- TODO: hold a conflict's resolution to a fresh token, which nothing
--- here can: a merge that keeps one side's `epoch` line, with the token
--- both sides retired, passes, and the merged tree stands on the
--- verdicts that side earned without the other's change. Enforcing it
--- needs what a tree alone does not say -- the tokens other branches
--- hold: have CI's merge queue (ci/orchestration.tl) refuse a change whose `epoch` token its base
--- did not hold but another open pull request's head does, once the
--- queue's driver reads open pull requests.
local function epoch_trouble(epoch: string, retired: {string}): string?
  local seen: mut {string:boolean} = {}
  for _, token in ipairs(retired) do
    if seen[token] == true then return string.format("`retired` holds %q twice", token) end
    seen[token] = true
  end
  local count, token = epoch_parts(epoch)
  if count == nil or token == nil then
    return string.format("`epoch` is %q, not a count, a dash and 8 lower-case hex digits",
      epoch)
  end
  if seen[token] == true then
    return string.format("`epoch`'s token %s is retired: a bump draws a new one", token)
  end
  if count ~= #retired + 1 then
    return string.format("`epoch`'s count is %d, not %d, one past the %d tokens `retired` " ..
        "holds: a bump appends the old token there and draws a new one", count,
      #retired + 1, #retired)
  end
  return nil
end

--- The tree's projection copied into memory: every module the harness
--- digests could hold ([`internal.build.test_key`]'s `harness` reads `modules` of
--- kind module and main, and the `imports` rows), so that `harness` can be
--- asked of an edited copy, as it is of the binary's. The digests of the
--- tree as it is come with it.
local function harness_copy(): Sqlite.Handle, test_key.Harness
  local db = assert(Sqlite.open(projection))
  local found, trouble = test_key.harness(db)
  assert(found ~= nil, trouble)
  local copy = assert(Sqlite.memory())
  assert(copy:exec("CREATE TABLE modules (path TEXT, kind TEXT, source_hash BLOB, " ..
      "bytecode BLOB); CREATE TABLE imports (path TEXT, requires TEXT)"))
  local rows = assert(db:rows("SELECT path, kind, source_hash, bytecode FROM modules " ..
      "WHERE kind IN ('module', 'main')"))
  for _, row in ipairs(rows) do
    assert(copy:run("INSERT INTO modules VALUES (?1, ?2, ?3, ?4)",
      { { text = row:text(1) }, { text = row:text(2) }, { blob = row:blob(3) },
        { blob = row:blob(4) } }))
  end
  for _, row in ipairs((assert(db:rows("SELECT path, requires FROM imports")))) do
    assert(copy:run("INSERT INTO imports VALUES (?1, ?2)",
      { { text = row:text(1) }, { text = row:text(2) } }))
  end
  local _, _ = db:close()
  return copy, found
end

--- `string.dump` of the Lua `source`, with its debug information or without: the bytecode of a module
--- the way the tree stores it, or what the core runs of it.
local function dumped(source: string, strip: boolean): string
  return string.dump(assert(load(source)), strip) -- checked: not_assignable
end

--- The digests the harness holds ([`internal.build.test_key`]'s `harness`) of `copy`
--- with the bytecode of `name` swapped for `bytecode`, as the tree
--- stores it, and put back.
local function edited_bytecode(copy: Sqlite.Handle, name: string, bytecode: string): test_key.Harness
  local was = support.nth(assert(copy:rows("SELECT bytecode FROM modules WHERE path = ?1",
    { { text = name } })), 1):blob(1)
  assert(copy:run("UPDATE modules SET bytecode = deflate(?1) WHERE path = ?2",
    { { blob = bytecode }, { text = name } }))
  local found, trouble = test_key.harness(copy)
  assert(copy:run("UPDATE modules SET bytecode = ?1 WHERE path = ?2",
    { { blob = was }, { text = name } }))
  assert(found ~= nil, trouble)
  return found
end

--- The digests the harness holds of `copy` with the source hash of `name` changed, and put back.
local function edited_source(copy: Sqlite.Handle, name: string): test_key.Harness
  assert(copy:run("UPDATE modules SET source_hash = source_hash || X'00' WHERE path = ?1",
    { { text = name } }))
  local found, trouble = test_key.harness(copy)
  assert(copy:run("UPDATE modules SET source_hash = substr(source_hash, 1, " ..
      "length(source_hash) - 1) WHERE path = ?1", { { text = name } }))
  assert(found ~= nil, trouble)
  return found
end

--- The modules whose digest is not the same in `edited` as in `whole`,
--- each after a space: "" where none moved.
local function moved_between(whole: test_key.Harness, edited: test_key.Harness): string
  local moved = ""
  for other, digest in pairs(whole.modules) do
    if edited.modules[other] ~= digest then moved = moved .. " " .. other end
  end
  return moved
end

--- Every key holds the harness's digest, so an edit to a module of the harness that changes what it
--- runs -- a constant, an instruction -- moves the part every key holds, and its own digest alone.
--- The module is swapped for a chunk of another meaning in the tree's projection, copied.
local function test_an_edit_to_a_harness_module_that_changes_what_it_does_moves_every_key()
  local copy, whole = harness_copy()
  local part = test_key.harness_part(harness_epoch.epoch, whole.digest)
  assert(part:find("^" .. harness_epoch.epoch:gsub("%-", "%%-") .. "%+%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x$"), part)
  local before = dumped("local x = 1\nreturn x\n", false)
  assert(#whole.names > 10, "too few modules held: " .. tostring(#whole.names))
  for _, name in ipairs(whole.names) do
    assert(whole.modules[name] ~= nil, name .. " is not held")
    local one = edited_bytecode(copy, name, before)
    -- A module swapped for a chunk that requires nothing may drop the modules only it brought in,
    -- which move too; its own digest always does.
    assert((moved_between(whole, one) .. " "):find(" " .. name .. " ", 1, true) ~= nil,
      "swapping " .. name .. " moved" .. moved_between(whole, one))
    assert(one.digest ~= whole.digest, "an edit to " .. name .. " left the harness's digest")
    assert(test_key.harness_part(harness_epoch.epoch, one.digest) ~= part,
      "an edit to " .. name .. " left what every key holds")
    -- Another meaning of the same module is another digest.
    if name == "internal.build.test_key" or name == "internal.build.test_worker" then
      local another = edited_bytecode(copy, name, dumped("local x = 2\nreturn x\n", false))
      assert(another.digest ~= one.digest and another.modules[name] ~= one.modules[name],
        "a constant of " .. name .. " moved nothing")
    end
  end
  local _, _ = copy:close()
end

--- A comment, a blank line, a line number or a local's name is in no bytecode the core runs, so an
--- edit to a harness module that changes only those moves no key: the stripped chunk is the same.
local function test_an_edit_to_a_harness_module_that_changes_nothing_it_runs_moves_no_key()
  local copy, whole = harness_copy()
  local plain = "local x = 1\nreturn x\n"
  local edits = {
    comment = "-- what this is for\nlocal x = 1 -- and why\nreturn x\n",
    blank_lines = "\n\n\nlocal   x = 1\n\nreturn x\n",
    renamed = "local renamed = 1\nreturn renamed\n",
  }
  -- The test means something only where the tree's bytecode differs for them.
  local first = edited_bytecode(copy, "internal.build.test_key", dumped(plain, false))
  for edit, source in pairs(edits) do
    assert(dumped(source, false) ~= dumped(plain, false), edit .. " left the unstripped bytecode as it was")
    local second = edited_bytecode(copy, "internal.build.test_key", dumped(source, false))
    assert(second.digest == first.digest and moved_between(first, second) == "",
      "a " .. edit .. " edit moved the harness's digest")
    assert(test_key.harness_part(harness_epoch.epoch, second.digest) ==
        test_key.harness_part(harness_epoch.epoch, first.digest), "a " .. edit .. " edit moved what every key holds")
  end
  -- Nor does the hash of the source the tree keeps beside the bytecode.
  local resourced = edited_source(copy, "internal.build.test_key")
  assert(resourced.digest == whole.digest and moved_between(whole, resourced) == "",
    "a module's source hash moved the harness's digest")
  local _, _ = copy:close()
end

--- The code that makes a key is held, and the runner around it is not: an
--- edit to internal/build/test.tl -- a progress line, the coverage it writes, how it
--- schedules workers -- moves no digest, whatever the edit to its bytecode,
--- and nor does one to what the two share (internal/build/test_state.tl, types only)
--- or to the reporter. That is every key but those of the tests the edit's
--- module reaches: an edit outside the harness moves only the keys of the tests whose closure holds it.
local function test_an_edit_outside_the_harness_moves_no_digest()
  local copy, whole = harness_copy()
  assert(whole.modules["internal.build.test_key"] ~= nil, "internal.build.test_key is not held")
  local edit = dumped("local x = 3\nreturn x\n", false)
  for _, runner in ipairs({ "internal.build.test", "internal.build.test_state", "internal.build.test_report" }) do
    assert(whole.modules[runner] == nil, runner .. " is held: its edits would move every key")
    local edited = edited_bytecode(copy, runner, edit)
    assert(edited.digest == whole.digest and moved_between(whole, edited) == "",
      "an edit to " .. runner .. " moved the harness's digest")
    local sourced = edited_source(copy, runner)
    assert(sourced.digest == whole.digest, "an edit to " .. runner .. "'s source moved the digest")
  end
  local _, _ = copy:close()
end

--- A `retired` of the bare counts "1" to `n`, as internal/build/harness_epoch.tl's
--- begins with the counts of the epochs that had no token.
local function counted(n: integer): mut {string}
  local retired: mut {string} = {}
  for i = 1, n do
    retired[i] = tostring(i)
  end
  return retired
end

--- `epoch` and `retired` are as internal/build/harness_epoch.tl says: a count and
--- a token no bump before used, the count one past the tokens retired.
--- A bare count -- as a conflict's resolution sets it -- fails here,
--- printing a fresh value.
local function test_the_epoch_is_a_count_and_an_unused_token()
  local trouble = epoch_trouble(harness_epoch.epoch, harness_epoch.retired)
  assert(trouble == nil, "internal/build/harness_epoch.tl: " .. tostring(trouble) .. ". " ..
      how_to_bump(harness_epoch.epoch, harness_epoch.retired))
end

--- What a bump's two edits, as `bump` prints them, leave `epoch` and
--- `retired` as.
local function applied(line: string, append: string?, retired: {string}): string, {string}
  local after: mut {string} = {}
  for i, token in ipairs(retired) do
    after[i] = token
  end
  if append ~= nil then after[#after + 1] = assert(append:match('^  "(%x+)",$'), append) end
  return assert(line:match('^harness_epoch%.epoch = "(.*)"$'), line), after
end

--- The form is held exactly; the count is held to `retired`, so a bump
--- of the count alone fails whether or not it retires the token it
--- keeps; and a bump as the guard prints it passes, and two drawn from
--- one value append the same line but set `epoch` apart.
local function test_the_guard_holds_the_epoch_to_its_retired_tokens()
  local retired = counted(7)
  assert(epoch_trouble("8-072f7458", retired) == nil)
  for _, malformed in ipairs({ "8", "", "8-", "-072f7458", "8-072f745", "8-072f74581",
      "8-072F7458", "8-072g7458", "x-072f7458", "8_072f7458", " 8-072f7458" }) do
    local trouble = epoch_trouble(malformed, retired)
    assert(trouble ~= nil and trouble:find("not a count, a dash", 1, true) ~= nil,
      string.format("%q was taken as an epoch: %s", malformed, tostring(trouble)))
  end
  local skipped = assert(epoch_trouble("9-072f7458", retired))
  assert(skipped:find("count is 9, not 8", 1, true), skipped)
  local more = counted(7)
  more[#more + 1] = "072f7458"
  local kept = assert(epoch_trouble("9-072f7458", more))
  assert(kept:find("072f7458 is retired", 1, true), kept)
  local twice = counted(7)
  twice[#twice + 1] = "7"
  local doubled = assert(epoch_trouble("9-aaaaaaaa", twice))
  assert(doubled:find('holds "7" twice', 1, true), doubled)
  -- Two branches bump from one value.
  local one, one_append = bump("8-072f7458", retired)
  local two, two_append = bump("8-072f7458", retired)
  assert(one_append == '  "072f7458",' and two_append == one_append, tostring(one_append))
  assert(one ~= two, "two bumps from one value drew one token: " .. one)
  local epoch, after = applied(one, one_append, retired)
  assert(epoch:match("^9%-"), epoch)
  assert(epoch_trouble(epoch, after) == nil, tostring(epoch_trouble(epoch, after)))
  -- Their conflict resolved as the epoch line's comment says: the bare
  -- count, with the token the merge retired; the guard fails and
  -- prints a bump that retires nothing more.
  local bare = assert(epoch_trouble("9", after))
  assert(bare:find("not a count, a dash", 1, true), bare)
  local line, append = bump("9", after)
  assert(append == nil, tostring(append))
  assert(how_to_bump("9", after):find("append nothing to `retired`", 1, true))
  local resolved, still = applied(line, append, after)
  assert(resolved:match("^9%-") ~= nil and resolved ~= epoch, resolved)
  assert(epoch_trouble(resolved, still) == nil, tostring(epoch_trouble(resolved, still)))
end

--- A require the harness never follows: cosmic's main hands the
--- command line to cmd.cosmic.dispatch, which a worker never reaches, since
--- main starts a worker ahead of it (cmd/cosmic/main.tl); a worker
--- requires cosmic.fuzz only for a `fuzz_*` function, whose file made its
--- target with cosmic.fuzz, so the module is in that test's closure;
--- and it requires internal.build.warm only where the test's module loaded it,
--- to do the work its closure keeps a process before it forks, so the
--- module is in that test's closure too.
local unfollowed: {string:{string:boolean}} = {
  ["cmd.cosmic.main"] = { ["cmd.cosmic.dispatch"] = true },
  ["internal.build.test_worker"] = { ["cosmic.fuzz"] = true, ["internal.build.warm"] = true },
}

--- Every module of the tree a module the harness runs requires by value
--- (what every worker loads, and the sandbox's maker, `harness_own`) is
--- in the harness's digest. Otherwise an edit to it moves neither a key
--- nor the digest. internal/build/zig.tl, which internal.build.caches requires, is such a
--- module: it decides where a declared cache is bound from.
local function test_the_harness_holds_what_it_runs_requires()
  local db = assert(Sqlite.open(projection))
  local found, trouble = test_key.harness(db)
  assert(found ~= nil, trouble)
  local named: mut {string:boolean} = {}
  for _, name in ipairs(found.names) do
    named[name] = true
  end
  named["internal.build.harness_epoch"] = true
  local by_value = assert(test_key.value_imports(db))
  local tree: mut {string:boolean} = {}
  for _, row in ipairs((assert(db:rows("SELECT path FROM modules")))) do
    tree[row:text(1)] = true
  end
  local missing: mut {string} = {}
  for _, name in ipairs(found.runs) do
    assert(tree[name] == true, name .. " is no module of the tree")
    for _, wanted in ipairs(by_value[name] or {}) do
      if tree[wanted] == true and named[wanted] ~= true and (unfollowed[name] or {})[wanted] ~= true then
        missing[#missing + 1] = name .. " requires " .. wanted
      end
    end
  end
  local _, _ = db:close()
  assert(#missing == 0, "the harness runs what its digest does not hold -- name each " ..
      "in internal/build/test_key.tl's `harness_own`, or internal/build/test_worker.tl's `worker.loads` where " ..
      "a worker loads it: " .. table.concat(missing, ", "))
end

--- The modules split off one of the harness that it does not hold, and why.
-- TODO: hold cosmic.sandbox.seatbelt too, and drop its entry, once macOS's
-- workers are held by a restriction, as Linux's are (internal/build/test_hold.tl):
-- its reason holds only while no macOS worker is.
local unheld_split: {string:string} = {
  ["internal.cosmic.relay_start"] = "it serves the network relay of a policy's `connect`, which no " ..
    "worker's policy has (a test reaches loopback alone), so it decides no worker's hold",
  ["cosmic.sandbox.seatbelt"] = "it compiles a Seatbelt profile, which holds a process " ..
    "only on macOS, where no worker is sandboxed",
}

--- A standard-library module of the harness held alone, whose requires are
--- not walked, holds what is split off it too: a module it requires by
--- value named after it, a submodule (cosmic.sandbox.policy, which
--- cosmic.sandbox's `merge` is, deciding a policy worker's grants) or a
--- sibling (`<name>_...`), is in the harness, unless `unheld_split`
--- says why not.
--- Otherwise an edit to the part split off would move no digest.
local function test_what_is_split_off_a_module_of_the_harness_is_held()
  local db = assert(Sqlite.open(projection))
  local found, trouble = test_key.harness(db)
  assert(found ~= nil, trouble)
  local by_value = assert(test_key.value_imports(db))
  local _, _ = db:close()
  local named: mut {string:boolean} = {}
  for _, name in ipairs(found.names) do
    named[name] = true
  end
  assert(named["cosmic.sandbox.policy"] == true, "cosmic.sandbox.policy is not held")
  local unheld: mut {string} = {}
  for _, name in ipairs(found.names) do
    if LibraryNames.has(name) then
      for _, wanted in ipairs(by_value[name] or {}) do
        local prefix = wanted:sub(1, #name + 1)
        if (prefix == name .. "." or prefix == name .. "_") and named[wanted] ~= true and
            unheld_split[wanted] == nil then
          unheld[#unheld + 1] = name .. " requires " .. wanted
        end
      end
    end
  end
  table.sort(unheld)
  assert(#unheld == 0, "the harness holds a module and not what is split off it -- name " ..
      "each in internal/build/test_key.tl's `harness_alone`: " .. table.concat(unheld, ", "))
  -- An entry of `unheld_split` that no module of the harness requires, or
  -- that the harness now holds, is stale.
  local required: mut {string:boolean} = {}
  for _, name in ipairs(found.names) do
    for _, wanted in ipairs(by_value[name] or {}) do
      required[wanted] = true
    end
  end
  local stale: mut {string} = {}
  for wanted in pairs(unheld_split) do
    if named[wanted] == true or required[wanted] ~= true then stale[#stale + 1] = wanted end
  end
  table.sort(stale)
  assert(#stale == 0, "`unheld_split` names " .. table.concat(stale, ", ") ..
      ", which the harness holds or no module of it requires: delete its entry")
end

--- The harness's standard-library modules (`cosmic.*`, `internal.cosmic.*`) are exactly those
--- internal/build/harness_epoch.tl's `library` names, each with its reason: a
--- module of the harness that comes to require another -- cosmic.time
--- for a clock the raw binding gives -- fails here with the rule,
--- rather than passing once its digest moves every key.
local function test_the_harness_names_its_library()
  local db = assert(Sqlite.open(projection))
  local found, trouble = test_key.harness(db)
  local _, _ = db:close()
  assert(found ~= nil, trouble)
  local held: mut {string:boolean} = {}
  local unnamed: mut {string} = {}
  for _, name in ipairs(found.names) do
    if LibraryNames.has(name) then
      held[name] = true
      if harness_epoch.library[name] == nil then unnamed[#unnamed + 1] = name end
    end
  end
  local unheld: mut {string} = {}
  for name, reason in pairs(harness_epoch.library) do
    assert(reason ~= "", name .. " is in `library` with no reason")
    if held[name] ~= true then unheld[#unheld + 1] = name end
  end
  table.sort(unnamed)
  table.sort(unheld)
  assert(#unnamed == 0, "the harness reaches " .. table.concat(unnamed, ", ") ..
      ", which internal/build/harness_epoch.tl's `library` does not name: a module of the harness " ..
      "reaches the host through raw bindings and the library `library` names, each " ..
      "with its reason; take what it needs from a raw binding, or name the module there " ..
      "with why the harness must reach it")
  assert(#unheld == 0, "internal/build/harness_epoch.tl's `library` names " ..
      table.concat(unheld, ", ") .. ", which no module of the harness reaches: " ..
      "delete its entry")
end

--- An edge of `imports` is followed unless the importer's bytecode
--- lacks the name it requires: a require spelt `require"x"`, or split
--- across lines, keeps the name there and is followed; a `local type`
--- one, which Teal erases, leaves none and is not.
local function test_value_imports_follows_every_spelling_of_a_require()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE modules (path TEXT, kind TEXT, bytecode BLOB); " ..
      "CREATE TABLE imports (path TEXT, requires TEXT)"))
  local compiled = dumped(table.concat({
    'local a = require"cosmic.fs"',
    'local b = require(',
    '  "cosmic.env")',
    'return a, b',
  }, "\n"), true)
  assert(db:run("INSERT INTO modules VALUES ('internal.build.x', 'module', deflate(?1))",
    { { blob = compiled } }))
  for _, wanted in ipairs({ "cosmic.fs", "cosmic.env", "cosmic.child" }) do
    assert(db:run("INSERT INTO imports VALUES ('internal.build.x', ?1)", { { text = wanted } }))
  end
  -- An importer the table holds no bytecode of is followed as it is.
  assert(db:run("INSERT INTO imports VALUES ('internal.build.y', 'cosmic.time')"))
  local by_value = assert(test_key.value_imports(db))
  local _, _ = db:close()
  local kept: mut {string:boolean} = {}
  for _, name in ipairs(by_value["internal.build.x"] or {}) do
    kept[name] = true
  end
  assert(kept["cosmic.fs"] == true and kept["cosmic.env"] == true, "a require's spelling dropped its edge")
  assert(kept["cosmic.child"] ~= true, "an edge the bytecode does not name was followed")
  assert((by_value["internal.build.y"] or {})[1] == "cosmic.time")
end

--- `declaration_modules` names, for each declaration, the modules it requires, directly or through the declarations
--- it requires, sorted: a cycle of declarations ends, a require spelled in a comment is none, and a declaration that
--- requires no module has no entry.
local function test_declaration_modules_follows_declarations_to_their_modules()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE decls (path TEXT, source BLOB)"))
  for _, row in ipairs({
      { "internal.cosmic.a", 'local type b = require("internal.cosmic.b")\nlocal type f = require("cosmic.failure")' },
      { "internal.cosmic.b", '-- not require("cosmic.gone")\nlocal type a = require("internal.cosmic.a")\n' ..
            'local type z = require("cosmic.zeta")' },
      { "internal.cosmic.c", "local record c end return c" },
  }) do
    assert(db:run("INSERT INTO decls VALUES (?1, deflate(?2))", { { text = row[1] }, { blob = row[2] } }))
  end
  local found = assert(test_key.declaration_modules(db))
  local _, _ = db:close()
  assert(table.concat(found["internal.cosmic.a"] or {}, " ") == "cosmic.failure cosmic.zeta",
    table.concat(found["internal.cosmic.a"] or {}, " "))
  assert(table.concat(found["internal.cosmic.b"] or {}, " ") == "cosmic.failure cosmic.zeta",
    table.concat(found["internal.cosmic.b"] or {}, " "))
  assert(found["internal.cosmic.c"] == nil, "a declaration that requires no module has an entry")
end

--- The edges `type_only_imports` names are the ones `value_imports`
--- leaves out, of the importers whose bytecode the table holds.
local function test_type_only_imports_is_what_value_imports_drops()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE modules (path TEXT, kind TEXT, bytecode BLOB); " ..
      "CREATE TABLE imports (path TEXT, requires TEXT)"))
  local compiled = dumped('local a = require"cosmic.fs" return a', true)
  assert(db:run("INSERT INTO modules VALUES ('internal.build.x', 'module', deflate(?1))",
    { { blob = compiled } }))
  assert(db:run("INSERT INTO modules VALUES ('internal.build.t_test', 'test', deflate(?1))",
    { { blob = compiled } }))
  for _, row in ipairs({ { "internal.build.x", "cosmic.fs" }, { "internal.build.x", "cosmic.child" },
      { "internal.build.y", "cosmic.time" }, { "internal.build.t_test", "cosmic.child" } }) do
    assert(db:run("INSERT INTO imports VALUES (?1, ?2)",
      { { text = row[1] }, { text = row[2] } }))
  end
  local erased = assert(test_key.type_only_imports(db))
  local _, _ = db:close()
  local edges = assert(erased["internal.build.x"], "a type-only edge was kept")
  assert(edges["cosmic.child"] == true, "a type-only edge was kept")
  assert(edges["cosmic.fs"] ~= true, "a value edge was dropped")
  assert(erased["internal.build.y"] == nil, "an importer with no bytecode lost an edge")
  assert(erased["internal.build.t_test"] == nil, "a test's own edge was dropped")
end
