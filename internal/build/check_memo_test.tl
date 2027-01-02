--- The memo of [`internal.build.check_memo`]: rows survive being written as text, a key
--- moves with the salt, the dialect and the bytes, and a run keeps the rows it
--- used.
local Array = require("cosmic.array")
local Held = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local check_memo = require("internal.build.check_memo")

local function test_rows_with_tabs_breaks_and_backslashes_come_back_as_written()
  local rows: {{string}} = {
    { "E", "a\tb", "c\nd", "e\\f", "" },
    { "H", "", "x\r\ny", "\\t", "\\" },
  }
  local back = check_memo.decode(check_memo.encode(rows))
  assert(#back == 2 and #back[1] == 5 and #back[2] == 5, #back)
  for i, row in ipairs(rows) do
    for j, field in ipairs(row) do
      assert(Array.at(Array.at(back, i), j) == field, tostring(i) .. "," .. tostring(j))
    end
  end
  assert(#check_memo.decode("") == 0)
end

local function test_plain_rows_beside_escaped_ones_and_empty_fields_come_back_as_written()
  local rows: {{string}} = {
    { "plain" },
    { "a", "" },
    { "" },
    { "x\\y", "\t" },
    { "after", "the", "escape" },
    { "", "", "" },
  }
  local back = check_memo.decode(check_memo.encode(rows))
  assert(#back == #rows, #back)
  for i, row in ipairs(rows) do
    local got = Array.at(back, i)
    assert(#got == #row, tostring(i) .. ": " .. tostring(#got))
    for j, field in ipairs(row) do
      assert(Array.at(got, j) == field, tostring(i) .. "," .. tostring(j))
    end
  end
end

--- On CI, or with `COSMIC_CORE_SALT=bytes`, a salt names the core by its bytes; elsewhere by its declarations, so a
--- core rebuilt with the same declarations keeps the rows. Where its bytes name it, a core whose
--- bytes cannot be read has no name.
local function test_the_core_is_named_by_its_bytes_on_ci_and_by_its_declarations_elsewhere()
  local function digest(): string?
    return "abc"
  end
  local function other(): string?
    return "def"
  end
  -- A tool that carries no declarations of the globals (this worker's closure store may not) names it by its bytes.
  local here = check_memo.core_name(digest, {})
  if here ~= "abc" then
    assert(here ~= nil and here:sub(1, 9) == "declared ", tostring(here))
    assert(check_memo.core_name(other, {}) == here, "another core of the same declarations")
  end
  assert(check_memo.core_name(digest, { GITHUB_ACTIONS = "false", COSMIC_CORE_SALT = "declarations" }) == here)
  assert(check_memo.core_name(digest, { GITHUB_ACTIONS = "true" }) == "abc")
  assert(check_memo.core_name(other, { GITHUB_ACTIONS = "true" }) == "def")
  assert(check_memo.core_name(digest, { COSMIC_CORE_SALT = "bytes" }) == "abc")
  local function none(): string? return nil end
  assert(check_memo.core_name(none, { GITHUB_ACTIONS = "true" }) == nil)
  assert(check_memo.core_name(none, { COSMIC_CORE_SALT = "bytes" }) == nil)
  -- Where the declarations name the core, its bytes are not read.
  local named = check_memo.core_name(none, {})
  assert(named == (if here == "abc" then nil else here end), tostring(named))
end

local function test_a_key_moves_with_the_salt_the_dialect_and_the_bytes()
  local base = check_memo.key("salt", "tl", "bytes")
  assert(base == check_memo.key("salt", "tl", "bytes"))
  assert(base ~= check_memo.key("other", "tl", "bytes"))
  assert(base ~= check_memo.key("salt", "decl", "bytes"))
  assert(base ~= check_memo.key("salt", "tl", "byte"))
end

--- A whole run of `kind` in `db` that uses only `keys`.
local function run_using(db: Sqlite.Handle, kind: string, keys: {string})
  assert(check_memo.prepare(db, kind))
  for _, key in ipairs(keys) do
    assert(check_memo.get(db, kind, key) ~= nil, key)
  end
  check_memo.finish(db, kind)
end

--- A row the last 8 runs of its kind did not use goes, so an edit and a revert (a probe, a bisect, a branch switch
--- and back) find the rows they had, and the table does not grow with each edit.
local function test_a_row_outlives_eight_runs_that_do_not_use_it()
  local db = assert(Sqlite.memory())
  assert(check_memo.prepare(db, "links"))
  check_memo.put(db, "links", "one", "1")
  check_memo.put(db, "links", "two", "2")
  check_memo.put(db, "markers", "one", "x")
  assert(check_memo.get(db, "links", "one") == "1" and check_memo.get(db, "links", "none") == nil)
  check_memo.finish(db, "links")
  -- Seven runs that use only `one`: `two` is still there for a revert to find.
  for _ = 1, 7 do
    run_using(db, "links", { "one" })
  end
  run_using(db, "links", { "one", "two" })
  -- Eight more without it: it goes, and the row of another kind stays.
  for _ = 1, 8 do
    run_using(db, "links", { "one" })
  end
  assert(check_memo.get(db, "links", "two") == nil and check_memo.get(db, "links", "one") == "1")
  assert(check_memo.get(db, "markers", "one") == "x")
  assert(db:close())
end

--- A row of a kind no check has any more goes with the first whole run of any kind; a partial run leaves it.
local function test_a_whole_run_drops_the_rows_of_a_kind_that_is_gone()
  local db = assert(Sqlite.memory())
  local function kinds_kept(): string
    local names: mut {string} = {}
    for _, row in ipairs((assert(db:rows("SELECT kind FROM check_memo ORDER BY kind")))) do
      names[#names + 1] = row:text(1)
    end
    return table.concat(names, " ")
  end
  assert(check_memo.prepare(db, "links"))
  assert(db:run("INSERT INTO check_memo (kind, key, value, used) VALUES ('gone', 'one', 'x', 1)"))
  check_memo.put(db, "markers", "one", "1")
  check_memo.put(db, "links", "one", "1")
  check_memo.finish(db, "links", true)
  assert(kinds_kept() == "gone links markers", kinds_kept())
  run_using(db, "links", { "one" })
  assert(kinds_kept() == "links markers", kinds_kept())
  Test.raises(function() local _, _ = check_memo.prepare(db, "gone") end, "does not list the kind gone")
  assert(db:close())
end

--- A memo of rows kept in a table without rowids, whose lookups read each row whole, is dropped and made again as a
--- table of rowids: its rows are gone, and the memo works on.
local function test_a_memo_without_rowids_is_made_again()
  local db = assert(Sqlite.memory())
  assert(db:run("CREATE TABLE check_memo (kind TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, " ..
      "used INTEGER NOT NULL, PRIMARY KEY (kind, key)) WITHOUT ROWID"))
  assert(db:run("INSERT INTO check_memo VALUES ('links', 'old', 'v', 1)"))
  assert(check_memo.prepare(db, "links"))
  assert(check_memo.get(db, "links", "old") == nil, "a row of the old table was kept")
  check_memo.put(db, "links", "new", "1")
  check_memo.finish(db, "links")
  local schema = assert(db:rows("SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = 'check_memo'"))
  local sql = assert(schema[1]):text(1)
  assert(sql:find("WITHOUT ROWID", 1, true) == nil, sql)
  assert(check_memo.prepare(db, "links"))
  assert(check_memo.get(db, "links", "new") == "1")
  check_memo.finish(db, "links")
  assert(db:close())
end

--- A key a run used is kept whatever its bytes, the quotes, backslashes and control bytes the list of used keys escapes.
local function test_a_used_key_of_any_bytes_is_kept()
  local db = assert(Sqlite.memory())
  local odd = 'a"b\\c\td\0e'
  assert(check_memo.prepare(db, "links"))
  check_memo.put(db, "links", odd, "1")
  check_memo.put(db, "links", "plain", "2")
  check_memo.finish(db, "links")
  for _ = 1, 8 do
    run_using(db, "links", { odd })
  end
  assert(check_memo.get(db, "links", odd) == "1", "a used key with odd bytes was dropped")
  assert(check_memo.get(db, "links", "plain") == nil, "an unused key was kept")
  assert(db:close())
end

--- A run that judged only some files keeps the rows it did not use, for the next whole run.
local function test_a_partial_run_drops_no_row()
  local db = assert(Sqlite.memory())
  assert(check_memo.prepare(db, "links"))
  check_memo.put(db, "links", "one", "1")
  check_memo.put(db, "links", "two", "2")
  check_memo.finish(db, "links")
  for _ = 1, 9 do
    assert(check_memo.prepare(db, "links"))
    assert(check_memo.get(db, "links", "one") == "1")
    check_memo.finish(db, "links", true)
  end
  assert(check_memo.get(db, "links", "two") == "2", "a partial run dropped a row it did not use")
  assert(db:close())
end

--- What one checkout's run wrote or used, a fresh checkout's run takes from the file they share and keeps in its own
--- memo, where it stands with the shared file gone. A checkout whose checking code is another's takes none of it, nor
--- does any take a row of a kind no checkout shares.
local function test_a_row_one_checkout_wrote_stands_in_another_of_the_same_code(tmp: string)
  local path = tmp .. "/checks.db"
  assert(check_memo.share(path, { code = "a" }))
  local first = assert(Sqlite.memory())
  assert(check_memo.prepare(first, "links"))
  check_memo.put(first, "links", "one", "1")
  check_memo.put(first, "markers", "one", "x")
  check_memo.finish(first, "links")
  assert(check_memo.prepare(first, "read"))
  check_memo.put(first, "read", "one", "here")
  check_memo.finish(first, "read")
  assert(check_memo.prepare(first, "c"))
  check_memo.put(first, "c", "one", "clean")
  check_memo.finish(first, "c")
  -- Neither written there, nor taken where the file holds one.
  local file = assert(Sqlite.open(path, { writable = true }))
  local written = assert(assert(file:rows("SELECT count(*) FROM check_memo_v1 WHERE kind = 'read'"))[1])
  assert(written:integer(1) == 0, "a row of a kind no checkout shares was written to the shared file")
  assert(file:run("INSERT INTO check_memo_v1 (code, kind, key, value, used_ns) VALUES ('a', 'read', 'two', 'x', 1)"))
  assert(file:close())
  local second = assert(Sqlite.memory())
  assert(check_memo.prepare(second, "c"))
  assert(check_memo.get(second, "c", "one") == "clean", "a result of the C check was not shared")
  check_memo.finish(second, "c")
  assert(check_memo.prepare(second, "links"))
  assert(check_memo.get(second, "links", "one") == "1", "a sibling's row was not taken")
  assert(check_memo.get(second, "links", "none") == nil)
  -- A kind is shared as it finishes: `markers` never did.
  assert(check_memo.get(second, "markers", "one") == nil, "a row of a kind that did not finish was shared")
  assert(check_memo.get(second, "read", "two") == nil, "a row of a kind no checkout shares was taken")
  check_memo.finish(second, "links")
  assert(not check_memo.share(nil))
  assert(check_memo.prepare(second, "links"))
  assert(check_memo.get(second, "links", "one") == "1", "the row taken was not kept in the checkout's own memo")
  check_memo.finish(second, "links")
  local third = assert(Sqlite.memory())
  assert(check_memo.prepare(third, "links"))
  assert(check_memo.get(third, "links", "one") == nil, "a run that shares none took a row")
  check_memo.finish(third, "links")
  -- Another code's checkout: the row is not its to stand on, and what it writes under the key is its own.
  assert(check_memo.share(path, { code = "b" }))
  local other = assert(Sqlite.memory())
  assert(check_memo.prepare(other, "links"))
  assert(check_memo.get(other, "links", "one") == nil, "a row stood under code that did not earn it")
  check_memo.put(other, "links", "one", "2")
  check_memo.finish(other, "links")
  assert(check_memo.share(path, { code = "a" }))
  local back = assert(Sqlite.memory())
  assert(check_memo.prepare(back, "links"))
  assert(check_memo.get(back, "links", "one") == "1", "another code's write replaced the row")
  check_memo.finish(back, "links")
  assert(not check_memo.share(nil))
  for _, db in ipairs({ first, second, third, other, back }) do
    assert(db:close())
  end
end

--- A row of a kind whose key names its own code stands in a checkout of any code, beside the rows of the others.
local function test_a_row_that_names_its_own_code_stands_under_any(tmp: string)
  local path = tmp .. "/checks.db"
  local function run(code: string, work: function(db: Sqlite.Handle))
    assert(check_memo.share(path, { code = code }))
    local db = assert(Sqlite.memory())
    assert(check_memo.prepare(db, "c"))
    assert(check_memo.prepare(db, "analysis", true))
    work(db)
    check_memo.finish(db, "analysis", false, true)
    check_memo.finish(db, "c")
    assert(not check_memo.share(nil))
    assert(db:close())
  end
  run("a", function(db: Sqlite.Handle)
    check_memo.put(db, "analysis", "one", "passed")
    check_memo.put(db, "c", "one", "clean")
  end)
  run("b", function(db: Sqlite.Handle)
    assert(check_memo.get(db, "analysis", "one") == "passed", "a row that names its own code was not taken")
    assert(check_memo.get(db, "c", "one") == nil, "a row stood under code that did not earn it")
  end)
end

--- A salt of a module's own code moves with its bytecode and the version, not with what it loads, and one of a module
--- with no bytecode is one no other is.
local function test_a_salt_of_its_own_code_moves_with_no_other_module()
  local edited = ""
  local reads: check_memo.Reads = {
    requires = function(name: string): ({string}) | (nil, Failure)
      return if name == "one" then { "two" } else {} end
    end,
    bytecode = function(name: string): (string) | (nil, Failure)
      if name == "none" then return nil, Failure.new("no module 'none' in the binary") end
      return "the bytecode of " .. name .. (if name == edited then ", edited" else "" end)
    end,
    holds = function(_: string): (boolean) | (nil, Failure) return true end,
    source = function(_: string): (string) | (nil, Failure) return nil, Failure.new("no source") end,
  }
  local base = check_memo.own_salt({ "one" }, "v", reads)
  assert(check_memo.own_salt({ "one" }, "w", reads) ~= base, "another version left the salt as it was")
  edited = "two"
  assert(check_memo.own_salt({ "one" }, "v", reads) == base, "an edit to a module it loads moved the salt")
  edited = "one"
  assert(check_memo.own_salt({ "one" }, "v", reads) ~= base, "an edit to the module left the salt as it was")
  assert(check_memo.own_salt({ "none" }, "v", reads) ~= check_memo.own_salt({ "none" }, "v", reads),
    "code that cannot be named gave a salt that matches")
end

--- A row a checkout takes from its own memo is not written to the shared file: the tool that made it may have been
--- of other code than the one the file would hold it under. A row it took from the file is, and stays there.
local function test_a_row_answered_by_the_checkouts_own_memo_is_not_shared(tmp: string)
  local own = assert(Sqlite.memory())
  assert(not check_memo.share(nil))
  assert(check_memo.prepare(own, "links"))
  check_memo.put(own, "links", "one", "1")
  check_memo.finish(own, "links")
  assert(check_memo.share(tmp .. "/checks.db", { code = "a" }))
  assert(check_memo.prepare(own, "links"))
  assert(check_memo.get(own, "links", "one") == "1")
  check_memo.put(own, "links", "two", "2")
  check_memo.finish(own, "links")
  local fresh = assert(Sqlite.memory())
  assert(check_memo.prepare(fresh, "links"))
  assert(check_memo.get(fresh, "links", "one") == nil, "a row another tool may have made was shared under this one's code")
  assert(check_memo.get(fresh, "links", "two") == "2")
  check_memo.finish(fresh, "links")
  assert(not check_memo.share(nil))
  assert(own:close())
  assert(fresh:close())
end

--- One run of a checkout that shares its rows through `path` at the time `now`, keeping `kept_bytes`: the keys of
--- `took` it found, having written `wrote`, each with a value of `size` bytes.
local function shared_run(path: string, now: integer, wrote: {string}, took: {string}, kept_bytes?: integer,
                          size?: integer): {string:boolean}
  assert(check_memo.share(path, { code = "a", kept_bytes = kept_bytes }))
  local db = assert(Sqlite.memory())
  assert(check_memo.prepare(db, "links"))
  local found: mut {string:boolean} = {}
  for _, key in ipairs(took) do
    found[key] = check_memo.get(db, "links", key) ~= nil
  end
  for _, key in ipairs(wrote) do
    check_memo.put(db, "links", key, string.rep("v", size or 1))
  end
  local _time <close> = Held.hold({ wall_ns = now })
  check_memo.finish(db, "links")
  assert(db:close())
  return found
end

local day <const> = 24 * 3600 * 1000000000

--- A shared row no run has used for thirty days goes when a run next settles; one used since stays.
local function test_a_shared_row_unused_for_thirty_days_goes(tmp: string)
  local path = tmp .. "/checks.db"
  local _ = shared_run(path, 1 * day, { "old", "kept" }, {})
  local taken = shared_run(path, 20 * day, {}, { "kept" })
  assert(taken["kept"] == true)
  local _ = shared_run(path, 40 * day, { "new" }, {})
  local left = shared_run(path, 41 * day, {}, { "old", "kept", "new" })
  assert(left["old"] == false, "a row unused for thirty days stayed")
  assert(left["kept"] == true and left["new"] == true, "a row used within thirty days went")
  assert(not check_memo.share(nil))
end

--- Past the bytes kept, the rows least lately used go first.
local function test_past_the_bytes_kept_the_least_lately_used_go(tmp: string)
  local path = tmp .. "/checks.db"
  local _ = shared_run(path, 1 * day, { "first" }, {}, 5000, 2000)
  local _ = shared_run(path, 2 * day, { "second" }, {}, 5000, 2000)
  local both = shared_run(path, 3 * day, {}, { "second" }, 5000)
  assert(both["second"] == true)
  -- A third row of 2000 bytes is past 5000 with the two before it: the one used longest ago goes.
  local _ = shared_run(path, 4 * day, { "third" }, {}, 5000, 2000)
  local left = shared_run(path, 5 * day, {}, { "first", "second", "third" }, 1000000)
  assert(left["first"] == false, "the row least lately used stayed past the bytes kept")
  assert(left["second"] == true and left["third"] == true, "a row used later went first")
  assert(not check_memo.share(nil))
end

--- A shared file with a damaged page is emptied by the run that meets it, at a lookup or a write, and the next run's
--- rows stand in it again.
local function test_a_damaged_shared_file_is_emptied(tmp: string)
  local path = tmp .. "/checks.db"
  local keys: mut {string} = {}
  for i = 1, 40 do
    local key = "key" .. tostring(i)
    keys[#keys + 1] = key
  end
  local function damage()
    local _ = shared_run(path, 1 * day, keys, {}, nil, 500)
    assert(not check_memo.share(nil))
    local bytes = assert(Fs.read(path))
    assert(#bytes > 4 * 4096)
    assert(Fs.write(path, bytes:sub(1, 4096) .. ("\xff"):rep(#bytes - 4096)))
  end
  local function empty(): boolean
    local file = assert(Sqlite.open(path))
    local names = assert(file:rows("SELECT name FROM sqlite_schema"))
    assert(file:close())
    return #names == 0
  end
  local function stands(): boolean
    local _ = shared_run(path, 2 * day, { "again" }, {})
    local found = shared_run(path, 3 * day, {}, { "again" })
    assert(not check_memo.share(nil))
    return found["again"] == true
  end
  damage()
  assert(check_memo.share(path, { code = "a" }))
  local db = assert(Sqlite.memory())
  assert(check_memo.prepare(db, "links"))
  assert(check_memo.get(db, "links", "key1") == nil)
  assert(empty(), "a lookup left the file damaged")
  check_memo.finish(db, "links")
  assert(db:close())
  assert(stands())
  damage()
  local _ = shared_run(path, 2 * day, { "key1" }, {})
  assert(empty() and stands(), "a write left the file damaged")
end

--- Rows are shared at the cache directory's place, wherever the compiles are; a run told to share none shares no rows.
local function test_rows_are_shared_in_the_cache_directory(tmp: string)
  assert(check_memo.shared_path({ COSMIC_BUILD_CACHE = "0", XDG_CACHE_HOME = tmp .. "/cache" }) == nil)
  assert(check_memo.shared_path({ COSMIC_BUILD_CACHE = tmp .. "/ci/cache.db", XDG_CACHE_HOME = tmp .. "/cache" }) ==
      tmp .. "/cache/cosmic/build/checks.db", "the compiles' file moves the shared rows")
  assert(check_memo.shared_path({ XDG_CACHE_HOME = tmp .. "/cache" }) == tmp .. "/cache/cosmic/build/checks.db")
  assert(check_memo.shared_path({}) == nil, "a run with no cache directory shares none")
end

--- A shared file that cannot be opened, or is not this user's alone to write, or is a link, is done without: the
--- checkout's own memo works as it did.
local function test_a_shared_file_that_cannot_be_trusted_is_done_without(tmp: string)
  local opened, why = check_memo.share(tmp .. "/none/checks.db", { code = "a" })
  assert(not opened and why ~= "", "a file in no directory was opened")
  assert(Fs.write(tmp .. "/open.db", "", 0x1b6))
  assert(sys.chmod(tmp .. "/open.db", 0x1b6))
  opened, why = check_memo.share(tmp .. "/open.db", { code = "a" })
  assert(not opened and why:find("writable by its group or others", 1, true) ~= nil, why)
  assert(Fs.write(tmp .. "/group.db", "", 0x1b4))
  assert(sys.chmod(tmp .. "/group.db", 0x1b4))
  opened, why = check_memo.share(tmp .. "/group.db", { code = "a" })
  assert(not opened and why:find("writable by its group or others", 1, true) ~= nil, why)
  assert(check_memo.share(tmp .. "/real.db", { code = "a" }))
  assert(not check_memo.share(nil))
  assert(sys.symlink(tmp .. "/real.db", tmp .. "/link.db"))
  opened, why = check_memo.share(tmp .. "/link.db", { code = "a" })
  assert(not opened and why:find("a symbolic link", 1, true) ~= nil, why)
  local db = assert(Sqlite.memory())
  assert(check_memo.prepare(db, "links"))
  check_memo.put(db, "links", "one", "1")
  assert(check_memo.get(db, "links", "one") == "1" and check_memo.get(db, "links", "none") == nil)
  check_memo.finish(db, "links")
  assert(db:close())
end

--- The code a shared row is held under is the bytecode of every module [`internal.build.fix`] reaches and the core: an edit to
--- a module it reaches through another moves it, one to a module it does not reach leaves it, and a tool that holds
--- a module it cannot read the bytecode of names none.
local function test_the_code_a_shared_row_is_held_under_is_the_closure_of_fix_and_the_core()
  local function coded(edited: string?, image: string, unread?: string): string?, string
    local graph: {string:{string}} = { ["internal.build.fix"] = { "internal.build.tree_checks", "cosmic.sys" },
      ["internal.build.tree_checks"] = { "lang.check" }, ["lang.check"] = { "lang.generics" }, ["lang.generics"] = {},
      ["internal.build.test"] = { "lang.check" } }
    return check_memo.code_of(image, {
      requires = function(name: string): ({string}) | (nil, Failure) return graph[name] or {} end,
      bytecode = function(name: string): (string) | (nil, Failure)
        if graph[name] == nil then
          return nil, Failure.new("no module '" .. name .. "' in the binary")
        end
        if name == unread then return nil, Failure.new("its bytecode does not inflate") end
        return "the bytecode of " .. name .. (if name == edited then ", edited" else "" end)
      end,
      holds = function(name: string): (boolean) | (nil, Failure) return graph[name] ~= nil end,
      source = function(_: string): (string) | (nil, Failure)
        return nil, Failure.new("no source")
      end,
    })
  end
  local base = assert(coded(nil, "core"))
  assert(#base == 64 and base == coded(nil, "core"))
  assert(base ~= coded("lang.generics", "core"), "an edit to a module fix reaches through others left the code as it was")
  assert(base == coded("internal.build.test", "core"), "an edit to a module fix does not reach moved the code")
  assert(base ~= coded(nil, "another core"), "another core left the code as it was")
  local none, why = coded(nil, "core", "lang.check")
  assert(none == nil and why == "lang.check: its bytecode does not inflate", why)
end

--- A salt names the code of a module by its bytecode and that of each module it loads, however far, as the tool holds
--- them, and not by the tree's text of it: an edit to a module loaded only through another moves it, and so does a
--- directory's module (lang/check/), another core and a declaration the tool holds. A declaration of the tree goes in by its bytes, and a tool that cannot name the code gives a
--- salt no other is.
local function test_a_salt_moves_with_the_code_each_module_loads(tmp: string)
  local root = tmp .. "/salted"
  assert(Fs.mkdirs(root .. "/lang/check"))
  assert(Fs.write(root .. "/lang/check/init.tl", "-- one\n"))
  assert(Fs.write(root .. "/lang/prelude.d.tl", "-- one\n"))
  local graph: {string: {string}} = { ["lang.check"] = { "lang.types" }, ["lang.types"] = { "cosmic.fs", "cosmic.sys" },
    ["cosmic.fs"] = {}, ["cosmic.sys"] = {} }
  local edited, unread, declared_text = "", "", "the declaration of cosmic.sys"
  local reads: check_memo.Reads = {
    requires = function(name: string): ({string}) | (nil, Failure) return graph[name] or {} end,
    bytecode = function(name: string): (string) | (nil, Failure)
      if graph[name] == nil or name == "cosmic.sys" then
        return nil, Failure.new("no module '" .. name .. "' in the binary")
      end
      if name == unread then return nil, Failure.new("its bytecode does not inflate") end
      return "the bytecode of " .. name .. (if name == edited then ", edited" else "" end)
    end,
    holds = function(name: string): (boolean) | (nil, Failure) return graph[name] ~= nil end,
    source = function(name: string): (string) | (nil, Failure)
      if name == "cosmic.sys" then return declared_text end
      return nil, Failure.new("no source")
    end,
  }
  local function salt(core?: string): string
    return check_memo.salt_of(root, { "lang/check/", "lang/prelude.d.tl" }, "v", core or "core", reads)
  end
  local base = salt()
  assert(base == salt())
  assert(Fs.write(root .. "/lang/check/init.tl", "-- two\n"))
  assert(base == salt(), "the tree's text of a module the tool holds moved the salt")
  edited = "cosmic.fs"
  local loaded = salt()
  assert(loaded ~= base, "an edit to a module loaded through another left the salt as it was")
  edited = "lang.check"
  assert(salt() ~= loaded and salt() ~= base, "an edit to the directory's module left the salt as it was")
  edited = ""
  assert(salt() == base)
  assert(salt("another core") ~= base, "another core left the salt as it was")
  declared_text = "the declaration of cosmic.sys, edited"
  assert(salt() ~= base, "an edit to a declaration the tool holds left the salt as it was")
  declared_text = "the declaration of cosmic.sys"
  assert(Fs.write(root .. "/lang/prelude.d.tl", "-- two\n"))
  local declared = salt()
  assert(declared ~= base, "an edit to a declaration left the salt as it was")
  assert(check_memo.salt_of(root, { "lang/check/", "lang/prelude.d.tl" }, "w", "core", reads) ~= declared,
    "another version left the salt as it was")
  unread = "lang.types"
  local unnamed = salt()
  assert(unnamed ~= declared and unnamed ~= salt(), "a tool that cannot name the code gave a salt that matches")
end

--- A salt of a projection moves with the source of each module its modules reach, however far and round a circle, and
--- with the version, and not with a module they do not reach. A table that cannot be read gives none.
local function test_a_closure_salt_moves_with_each_module_reached()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE modules (path TEXT PRIMARY KEY, source_hash BLOB NOT NULL) WITHOUT ROWID; " ..
      "CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL, PRIMARY KEY (path, requires)) WITHOUT ROWID; " ..
      "INSERT INTO modules VALUES ('a', X'01'), ('b', X'02'), ('c', X'03'), ('apart', X'04'); " ..
      "INSERT INTO imports VALUES ('a', 'b'), ('b', 'a'), ('b', 'c'), ('b', 'declared'), ('apart', 'a')"))
  local function salt(version?: string): string
    return (assert(check_memo.closure_salt(db, { "a" }, version or "v")))
  end
  local base = salt()
  assert(base == salt() and base ~= salt("w"))
  assert(db:exec("UPDATE modules SET source_hash = X'05' WHERE path = 'apart'"))
  assert(salt() == base, "a module that is not reached moved the salt")
  assert(db:exec("UPDATE modules SET source_hash = X'05' WHERE path = 'c'"))
  assert(salt() ~= base, "an edit to a module reached through another left the salt as it was")
  assert(db:exec("DROP TABLE modules"))
  local none, why = check_memo.closure_salt(db, { "a" }, "v")
  assert(none == nil and why:find("reading the modules: ", 1, true) == 1, why)
  assert(db:exec("DROP TABLE imports"))
  none, why = check_memo.closure_salt(db, { "a" }, "v")
  assert(none == nil and why:find("reading the imports: ", 1, true) == 1, why)
  assert(db:close())
end

--- Turns buffered writes off as it closes, so that a test that fails leaves them off.
local class Unbuffering
  function __close(self)
    check_memo.buffer_writes(false)
  end
end

--- With writes buffered, as a narrowed run's are, no transaction is held while a run checks: another handle writes the
--- file meanwhile. Each kind's rows go in at its finish, and where another run holds the write lock then, they are
--- dropped at once rather than waited for.
local function test_buffered_writes_hold_no_lock_and_give_way_to_a_writer(tmp: string)
  local path = tmp .. "/memo.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  local other = assert(Sqlite.open(path, { writable = true }))
  other:busy_timeout(0)
  local _unbuffering <close>: Unbuffering = {}
  check_memo.buffer_writes(true)
  assert(check_memo.prepare(db, "links"))
  check_memo.put(db, "links", "one", "1")
  assert(check_memo.get(db, "links", "one") == "1", "a buffered row is not read back")
  assert(check_memo.peek(db, "links", "one") == "1", "a buffered row is not peeked")
  -- nothing holds the file: another run writes it at once
  assert(other:exec("BEGIN IMMEDIATE"))
  assert(other:exec("COMMIT"))
  check_memo.finish(db, "links", true)
  assert(check_memo.prepare(db, "links"))
  assert(check_memo.get(db, "links", "one") == "1", "the buffered row was not written at its finish")
  check_memo.put(db, "links", "two", "2")
  assert(check_memo.prepare(db, "example"))
  check_memo.put(db, "example", "three", "3")
  assert(check_memo.prepare(db, "tree-run"))
  -- another run holds the write lock: the finish does not wait, and its row is dropped; a kind with nothing to write
  -- takes no lock at all
  assert(other:exec("BEGIN IMMEDIATE"))
  check_memo.finish(db, "links", true)
  check_memo.finish(db, "tree-run", true)
  assert(other:exec("COMMIT"))
  -- the other kind on the same handle still goes in once the lock is free
  check_memo.finish(db, "example", true)
  check_memo.buffer_writes(false)
  assert(check_memo.prepare(db, "links"))
  assert(check_memo.get(db, "links", "two") == nil, "a row was written while another run held the lock")
  assert(check_memo.get(db, "links", "one") == "1")
  check_memo.finish(db, "links", true)
  assert(check_memo.prepare(db, "example"))
  assert(check_memo.get(db, "example", "three") == "3", "a kind finished after another's drop was not written")
  check_memo.finish(db, "example", true)
  assert(other:close())
  assert(db:close())
end
