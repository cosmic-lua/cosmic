--- The compile cache a standalone run and `cosmic -e` keep ([`internal.build.standalone`]), run as this program. Its key is the
--- binary's boot hash, which only the tree's projection records (a test's closure store records none, and its children
--- keep nothing), so these tests read the projection (`o/cosmic.db`).

local Array = require("cosmic.array")
local artifact = require("internal.build.artifact")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local tool_fixture = require("internal.build.tool_fixture")

--- The program itself, started with the projection as its store: a kept compile is keyed on the boot hash the
--- projection records, and the closure store a test is otherwise given records none.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" } } }

--- The kept compiles in `dir`: the files named `.lua`, or with another `ending`.
local function lua_of(dir: string, ending?: string): {string}
  local found: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(dir)))) do
    if String.ends_with(name, ending or ".lua") then found[#found + 1] = name end
  end
  return found
end

--- The compile cache is trusted when read back, so it is kept only in
--- a directory no one else can write: never a `/tmp` fallback when no
--- cache home is set, and not in one others could have planted Lua in.
local function test_the_compile_cache_is_kept_only_where_others_cannot_write(tmp: string)
  local script = tmp .. "/script.tl"
  assert(Fs.write(script, "return function(_argv: {string}): integer return 3 end\n"))
  local function run(env: {string:string}): integer
    local started = Test.cosmic({ "--standalone", script }, {
      env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
    })
    local result = assert(Child.run(started.argv, started.options))
    local code = result.code
    assert(code ~= nil, "a signal ended the run: " .. tostring(result.signal))
    return code
  end
  local cache = tmp .. "/cache"
  assert(run({ XDG_CACHE_HOME = cache }) == 3)
  local kept = lua_of(cache .. "/cosmic/standalone")
  assert(#kept == 1, tostring(#kept))
  local name = Array.at(kept, 1)
  local st = assert(Fs.stat(cache .. "/cosmic/standalone/" .. name))
  assert((st.mode & 0x1ff) == 0x180, tostring(st.mode))
  -- a planted file in a directory others can write is never run
  assert(Fs.write(cache .. "/cosmic/standalone/" .. name, "return function() return 9 end"))
  assert(sys.chmod(cache .. "/cosmic/standalone", 0x1ff))
  assert(run({ XDG_CACHE_HOME = cache }) == 3)
  -- with no cache home at all, it still runs, compiling afresh
  assert(run({}) == 3)
end

--- What a program's files require is kept by their text, so a later run finds the same modules, and a changed file its new ones.
local function test_what_a_program_requires_is_kept_for_its_texts(tmp: string)
  local cache = tmp .. "/cache"
  assert(Fs.mkdirs(tmp .. "/app"))
  local function put(name: string, text: string) assert(Fs.write(tmp .. "/app/" .. name, text)) end
  local function run(): integer?
    local started = Test.cosmic({ "main.tl" }, {
      cwd = tmp .. "/app", env = { XDG_CACHE_HOME = cache }, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
    })
    return assert(Child.run(started.argv, started.options)).code
  end
  put("main.tl", 'local one = require("one")\nreturn function(_argv: {string}): integer return one.value end\n')
  put("one.tl", "local record one value: integer end\none.value = 4\nreturn one\n")
  put("two.tl", "local record two value: integer end\ntwo.value = 6\nreturn two\n")
  assert(run() == 4)
  local dir = cache .. "/cosmic/standalone"
  local kept = lua_of(dir, ".requires")
  assert(#kept == 1, tostring(#kept))
  local path = dir .. "/" .. Array.at(kept, 1)
  local before = assert(Fs.read(path))
  assert(before:find(" one\n", 1, true) ~= nil, before)
  assert(run() == 4 and assert(Fs.read(path)) == before)
  -- A run takes the names from the list. One that read the texts would write the list again, without this name.
  local more = before:gsub(" one\n", " one absent\n")
  assert(Fs.write(path, more))
  local _ = run()
  assert(assert(Fs.read(path)) == more)
  assert(Fs.write(path, before))
  put("one.tl", 'local two = require("two")\nlocal record one value: integer end\none.value = two.value + 1\nreturn one\n')
  assert(run() == 7)
  put("two.tl", "local record two value: integer end\ntwo.value = 8\nreturn two\n")
  assert(run() == 9)
  -- A list that was cut short only costs the reading of the texts.
  assert(Fs.write(path, before:sub(1, 20)))
  assert(run() == 9)
end

--- A run that compiled its program starts it in a new process image, so that it holds no more memory than the next run. The program keeps its words, its
--- input and the descriptors it was given, and does not see how it was started.
local function test_a_run_that_compiled_keeps_no_compiler(tmp: string)
  assert(Fs.write(tmp .. "/one.tl", [[
local sys = require("cosmic.sys")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
assert(Env.get("COSMIC_RUN_BUILT") == nil)
print(table.concat(arg, "|"), Fs.stdin:read(9), sys.read(7, 9), assert(sys.memory_census()).lua)
]]))
  assert(Fs.write(tmp .. "/given", "given"))
  local function run(): integer
    local given = assert(sys.open(tmp .. "/given", sys.O_RDONLY))
    local started = Test.cosmic({ "one.tl", "a", "b c" }, { cwd = tmp, env = { XDG_CACHE_HOME = tmp .. "/cache" }, input = "in", fds = { [7] = given },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
    local result = assert(Child.run(started.argv, started.options))
    assert(sys.close(given))
    local lua = (result.stdout or ""):match("^a|b c\tin\tgiven\t(%d+)\n$")
    assert(lua ~= nil, tostring(result.stdout) .. tostring(result.stderr))
    return assert(math.tointeger(lua))
  end
  local first, second = run(), run()
  assert(first < second + (1 << 20), ("the first run has %d bytes, the second %d"):format(first, second))
end

--- A host program has no descriptor to hand to its next start, and refuses calls about its own. It starts a file again too.
local function test_a_host_program_starts_a_compiled_file_again(tmp: string)
  local parts = assert(artifact.split(assert(Fs.read(assert(Proc.executable())))))
  local tool = tmp .. "/cosmic-host"
  assert(Fs.write(tool, assert(artifact.host_program(assert(artifact.trusted_core()), parts.database)), 0x1ed))
  assert(Fs.write(tmp .. "/one.tl", "print('one')\n"))
  for _ = 1, 2 do
    local result = assert(Child.run({ tool, "one.tl" }, { cwd = tmp, env = { XDG_CACHE_HOME = tmp .. "/cache" }, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(30) }))
    assert(result.stdout == "one\n", tostring(result.stdout) .. tostring(result.stderr))
  end
  assert(#lua_of(tmp .. "/cache/cosmic/standalone") == 1)
end

--- A kept compile no run has used in thirty days is removed by the sweep a fresh compile makes, at most once a day;
--- one a run reads is dated again, so it stays, and a file of no kept compile's name is left.
local function test_a_kept_compile_unused_for_thirty_days_is_removed(tmp: string)
  assert(not Store.booting(), "the projection records no boot hash")
  local dir = tmp .. "/cache/cosmic/standalone"
  local function run(name: string, code: integer)
    assert(Fs.write(tmp .. "/" .. name, ("return function(_argv: {string}): integer return %d end\n"):format(code)))
    local started = Test.cosmic({ "--standalone", name }, { env = { XDG_CACHE_HOME = tmp .. "/cache" },
      cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
    local r = assert(Child.run(started.argv, started.options))
    assert(r.code == code, tostring(r.code) .. tostring(r.stderr))
  end
  local now = Clock.now_ns() // 1000000000
  local old = now - 40 * 24 * 3600
  run("a.tl", 3)
  local kept = Array.at(lua_of(dir), 1)
  assert(Fs.set_mtime(dir .. "/" .. kept, old))
  run("a.tl", 3)
  assert(assert(Fs.stat(dir .. "/" .. kept)).mtime > old, "a read did not date the kept compile's use")
  local recent = now - 3600
  assert(Fs.set_mtime(dir .. "/" .. kept, recent))
  run("a.tl", 3)
  assert(assert(Fs.stat(dir .. "/" .. kept)).mtime == recent, "a read dated a use dated within the day")
  local stale = dir .. "/" .. string.rep("a", 64) .. ".lua"
  local writing = dir .. "/" .. string.rep("b", 64) .. ".lua.writing.1.2"
  local short = dir .. "/abc.lua"
  local other = dir .. "/notes"
  local link = dir .. "/" .. string.rep("c", 64) .. ".lua"
  local required = dir .. "/" .. string.rep("d", 64) .. ".requires"
  for _, path in ipairs({ stale, writing, required, short, other }) do
    assert(Fs.write(path, "return 0", 0x180))
    assert(Fs.set_mtime(path, old))
  end
  assert(Fs.symlink(other, link))
  -- A sweep dated in the future, as a clock set back leaves it, spares nothing.
  assert(Fs.set_mtime(dir .. "/.swept", now + 2 * 24 * 3600))
  run("b.tl", 4)
  assert(not assert(Fs.status(stale)).exists and not assert(Fs.status(writing)).exists and not assert(Fs.status(required)).exists,
    "a stale kept compile or its temporary was left")
  assert(assert(Fs.status(dir .. "/" .. kept)).exists and assert(Fs.status(other)).exists and
      assert(Fs.status(short)).exists and sys.lstat(link) ~= nil,
    "the sweep removed what it should keep")
  assert(Fs.write(stale, "return 0", 0x180))
  assert(Fs.set_mtime(stale, old))
  run("c.tl", 5)
  assert(assert(Fs.status(stale)).exists, "a second sweep ran within the day")
end

--- A clean compile of a file or of a `-e` chunk is kept, so a second run of it loads no checker, about a hundred modules
--- that cost a cached run more than the rest of it; a chunk's is kept apart from a file's: a file of the same text is still
--- checked as a file, and refused for the tool's own module a chunk may take.
local function test_a_compile_is_kept_and_a_chunks_apart_from_a_files(tmp: string)
  assert(not Store.booting(), "the projection records no boot hash")
  local chunk = 'local exit_status = require("internal.build.exit_status") print(exit_status.uncompiled) return 0'
  assert(Fs.write(tmp .. "/same.tl", chunk))
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  local function run(words: {string}, profile?: string): Child.Result
    local given: mut {string: string} = { XDG_CACHE_HOME = env.XDG_CACHE_HOME }
    if profile ~= nil then given["COSMIC_PROFILE"] = profile end
    local started = Test.cosmic(words, { env = given, cwd = tmp, stdout = "capture",
      stderr = "capture", timeout_ns = Clock.seconds(30) })
    local r = assert(Child.run(started.argv, started.options))
    return r
  end
  local function refused_as_a_file()
    local r = run({ "--standalone", "same.tl" })
    assert(r.code == 4 and r.stdout == "", tostring(r.code) .. tostring(r.stdout) .. tostring(r.stderr))
  end
  -- Runs `words` twice, each printing `out`: the first loads the checker, and the second takes its compile and does not.
  local function kept(what: string, words: {string}, out: string)
    for round = 1, 2 do
      local dir = ("%s/prof-%s-%d"):format(tmp, what, round)
      local r = run(words, dir)
      assert(r.ok and r.stdout == out, what .. tostring(round) .. tostring(r.stdout) .. tostring(r.stderr))
      local loaded = tool_fixture.loaded(dir)
      assert(loaded["internal.build.standalone"] == true, ("run %d of the %s wrote no profile"):format(round, what))
      local checked = loaded["lang.alone"] == true
      assert(checked == (round == 1), ("run %d of the %s loaded the checker: %s"):format(round, what, tostring(checked)))
    end
  end
  refused_as_a_file()
  kept("chunk", { "-e", chunk }, "4\n")
  assert(Fs.write(tmp .. "/clean.tl", 'print("clean")\n'))
  kept("file", { "--standalone", "clean.tl" }, "clean\n")
  refused_as_a_file()
end
