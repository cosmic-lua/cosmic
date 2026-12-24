--- What [`c.check`] makes of clang's static analyzer over the files it is told to analyze (`cosmic fix` names the
--- core's own): a finding fails the file with its line, a clean file passes, and the memo keeps only a pass.
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local c = require("internal.build.c")
local gen_syscalls = require("internal.build.gen_syscalls")
local type Landed = require("internal.build.landed")
local landed_fixture = require("internal.build.landed_fixture")

--- The pinned zig, which a check starts itself where it is installed, and the headers the core's C is read with.
Test.policy{
  grants = {
    { path = "bin/zig.pin", letters = "r" },
    { path = "ci/cosmic-driver.pin", letters = "r" },
    { path = "core/", letters = "r" },
    { path = "vendor/cares/include/", letters = "r" },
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

local dereferenced = [[
int probe(int x);
int probe(int x) {
  int *p = 0;
  if (x > 1) return 0;
  return *p;
}
]]

local guarded = [[
int probe(int x);
int probe(int x) {
  int value = 0;
  int *p = &value;
  if (x > 1) return 0;
  return *p;
}
]]

--- The analyzer's findings of `case.c` under `tmp`, each as `line rule`, with outcomes kept in `store`.
local function analyzed(tmp: string, store: Sqlite.Handle): {string}
  local outcome = assert(c.check(root, { "case.c" }, tmp, nil, store, { ["case.c"] = true })[1])
  local found = outcome.findings
  assert(found ~= nil, outcome.trouble)
  local out: mut {string} = {}
  for _, f in ipairs(found) do
    if f.rule == "analyzer" then out[#out + 1] = tostring(f.line) .. " " .. f.message end
  end
  return out
end

--- How many rows of `kind` the memo `store` holds.
local function rows_kept(store: Sqlite.Handle, kind: string): integer
  local rows = assert(store:rows("SELECT count(*) FROM check_memo WHERE kind = ?1", { { text = kind } }))
  return assert(rows[1]):integer(1)
end

--- What judges the dumps alone (here the most bytes read of one) has each made again, and leaves the analyzer's pass.
local function test_a_pass_outlives_what_only_the_dumps_are_judged_by(tmp: string)
  local store = assert(Sqlite.open(":memory:", { writable = true }))
  assert(Fs.write(tmp .. "/case.c", guarded))
  assert(#analyzed(tmp, store) == 0)
  local dumps = rows_kept(store, "c")
  assert(rows_kept(store, "analysis") == 1, "the pass was not kept")
  assert(assert(c.check(root, { "case.c" }, tmp, 1 << 24, store, { ["case.c"] = true })[1]).findings ~= nil)
  assert(rows_kept(store, "c") == dumps * 2 and rows_kept(store, "analysis") == 1, "the file was analyzed again")
end

local function test_the_analyzer_fails_a_null_dereference_and_passes_its_fix(tmp: string)
  local store = assert(Sqlite.open(":memory:", { writable = true }))
  assert(Fs.write(tmp .. "/case.c", dereferenced))
  local first = analyzed(tmp, store)
  assert(#first == 1 and first[1]:find("^5 Dereference of null pointer") ~= nil, table.concat(first, "\n"))
  -- A finding is never kept, so the same text is analyzed again and found again.
  assert(table.concat(analyzed(tmp, store), "\n") == table.concat(first, "\n"))
  assert(Fs.write(tmp .. "/case.c", guarded))
  local after = analyzed(tmp, store)
  assert(#after == 0, table.concat(after, "\n"))
  -- No file but those it names is analyzed.
  assert(Fs.write(tmp .. "/case.c", dereferenced))
  local outcome = assert(c.check(root, { "case.c" }, tmp, nil, store)[1])
  for _, f in ipairs((assert(outcome.findings, outcome.trouble))) do
    assert(f.rule ~= "analyzer", f.message)
  end
end

--- Code only one target compiles is analyzed for that target, on every host, and what two targets find is said once.
local function test_the_analyzer_reads_the_branches_of_every_target(tmp: string)
  local function found(text: string): string
    assert(Fs.write(tmp .. "/case.c", text))
    local outcome = assert(c.check(root, { "case.c" }, tmp, nil, nil, { ["case.c"] = true })[1])
    local out: mut {string} = {}
    for _, f in ipairs((assert(outcome.findings, outcome.trouble))) do
      if f.rule == "analyzer" then
        out[#out + 1] = tostring(f.line) .. " " .. table.concat(assert(f.variants), ",")
      end
    end
    return table.concat(out, "\n")
  end
  assert(found("#ifdef __APPLE__\n" .. dereferenced .. "#endif\n") == "6 aarch64-macos")
  assert(found("#ifdef __aarch64__\n" .. dereferenced .. "#endif\n") == "6 aarch64-linux-musl")
  assert(found("#ifndef __APPLE__\n#endif\n" .. dereferenced) == "7 x86_64-linux-musl,aarch64-macos")
end

--- A file whose compile reads what it read where main's checks ran passes the analyzer there, and is not analyzed; a
--- tree whose every file is so is not compiled either. One file changed has the others dumped again and not analyzed.
local function test_what_main_checked_is_not_checked_again(tmp: string)
  local source = landed_fixture.new()
  source:hold_code(tmp, { "internal.build.c" })
  for _, path in ipairs({ "bin/zig.pin", "ci/cosmic-driver.pin" }) do
    source:hold(tmp, path, assert(Fs.read(root .. "/" .. path)))
  end
  -- The module of the C checks is the `init.tl` of its directory, which the fixture names by the module alone.
  source:hold(tmp, "internal/build/c/init.tl", "-- the C checks\n")
  -- What only the analyzer finds, and what every dump finds under the core's warnings.
  source:hold(tmp, "analyzed.c", dereferenced)
  source:hold(tmp, "dumped.c", "int unread(void);\nint unread(void) {\n  int value = 1;\n  return 0;\n}\n")
  local files = { "analyzed.c", "dumped.c" }
  --- Whether each file passes in a run with a memo of its own, by its name.
  local function passes(store: Sqlite.Handle, asked: boolean): {string: boolean}
    local out: mut {string: boolean} = {}
    local landed = if asked then function(): Landed? return source:landed(tmp) end else nil end
    for _, outcome in ipairs(c.check(tmp, files, nil, nil, store, { ["analyzed.c"] = true }, true, landed)) do
      local findings = outcome.findings
      out[outcome.file] = findings ~= nil and #findings == 0
    end
    return out
  end
  local store = assert(Sqlite.open(":memory:", { writable = true }))
  local none = passes(assert(Sqlite.open(":memory:", { writable = true })), false)
  assert(none["analyzed.c"] ~= true and none["dumped.c"] ~= true, "the files hold nothing to find")
  local all = passes(store, true)
  assert(all["analyzed.c"] == true and all["dumped.c"] == true, "a file main checked was checked again")
  -- What main passed is not kept as clang's own word, which a run of any code and core would take.
  assert(rows_kept(store, "analysis") == 0, "a pass taken from main was kept as one clang gave here")
  -- The next run finds it in the memo, and asks no base.
  local before = source.asked
  all = passes(store, true)
  assert(all["analyzed.c"] == true and all["dumped.c"] == true and source.asked == before)

  assert(Fs.write(tmp .. "/analyzed.c", "/* changed */\n" .. dereferenced))
  local one = passes(assert(Sqlite.open(":memory:", { writable = true })), true)
  assert(one["analyzed.c"] ~= true, "a changed file was not analyzed")
  assert(one["dumped.c"] ~= true, "what every file refers to was not read again")
  assert(Fs.write(tmp .. "/analyzed.c", dereferenced))
  --- Whether a run with a memo of its own, in a tree where `path` is not what it was at the base, passes each file.
  local function passes_without(path: string): {string: boolean}
    local text = source.files[path]
    if text == nil then
      source.files[path] = ""
    else
      assert(Fs.write(tmp .. "/" .. path, text .. "\n"))
    end
    local moved = passes(assert(Sqlite.open(":memory:", { writable = true })), true)
    if text ~= nil then
      assert(Fs.write(tmp .. "/" .. path, text))
    else
      source.files[path] = nil
    end
    return moved
  end
  -- What makes the analyzer's command line and reads its report, what names all it reads, what chooses the files, the
  -- compiler, and a file that is gone.
  for _, path in ipairs({ "internal/build/c/init.tl", "internal/build/c/inputs.tl", "internal/build/fix/init.tl",
      "bin/zig.pin", "vendor/gone.inc" }) do
    local moved = passes_without(path)
    assert(moved["analyzed.c"] ~= true and moved["dumped.c"] ~= true, "a change to " .. path .. " did not check the files")
  end
  -- The rules, what they load, and what they hold every file to judge the dumps alone.
  for _, path in ipairs({ "internal/build/c/rules.tl", "cosmic/string.tl", gen_syscalls.targets[1]!.target.header }) do
    local moved = passes_without(path)
    assert(moved["analyzed.c"] == true, "a change to " .. path .. " had a file analyzed again")
    assert(moved["dumped.c"] ~= true, "a change to " .. path .. " did not check the dumps")
  end
end

--- A run passes on clang's report that it found nothing: not on one with a finding, one cut short, or none.
local function test_only_a_whole_report_of_nothing_passes()
  local empty = '<plist version="1.0">\n<dict>\n <key>diagnostics</key>\n <array>\n </array>\n <key>files</key>\n' ..
    ' <array>\n </array>\n</dict>\n</plist>\n'
  assert(c.reports_nothing(empty))
  assert(not c.reports_nothing(empty:sub(1, -4)))
  assert(not c.reports_nothing((empty:gsub("<array>", "<array>\n  <dict></dict>", 1))))
  assert(not c.reports_nothing(""))
end
