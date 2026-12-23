--- What the caches answer is what a run with none answers. A drawn
--- sequence of edits is made to a small project, and `cosmic check` or
--- `cosmic test` runs after each with the caches the runs before it left:
--- those of the project's build directory (what it staged, its compiles,
--- the files it knows to be laid out, its test records) and the compiles
--- that checkouts share, which alone serve where the project moves to
--- another directory: a verdict of a test that no sandbox holds is of the
--- directory it ran in. Then both verbs run again, and once
--- more with no cache and a new build directory: any difference is a stale
--- answer.
---
--- The edits are those that a key can miss: a file put back as it was, one
--- of the same size and date as the one before it, one moved, renamed
--- over another or only touched, and a fault in a file that another
--- file's answer rests on. The tool knows a file by its date only two
--- seconds after the last edit of it, so in most inputs only the first
--- edit of a file meets that. What `check` keeps of cosmic's own tree alone
--- is not covered, since no other project has it: the verdict of a whole
--- run ([`internal.build.fix.verdict`]), what it read of each file
--- ([`internal.build.fix.read_memo`]), and the verdicts of the links and
--- of the tree checks.
---
--- The runs start the program, so an input costs seconds: a plain run
--- checks a few, a deep one (`cosmic test --fuzz-deep`) as many as its
--- time allows.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")
local sys = require("cosmic.sys")

--- The program itself, which the property starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, timeout = 120 }

--- The inputs a run that is not deep checks.
local PLAIN_ITERS <const> = 8

--- A module with a function `value` whose body adds `add`, of a type `kind`.
local function module(name: string, add: string, kind: string): string
  return ("local record %s end\n\n--- Adds to `x`.\nfunction %s.value(x: %s): %s\n  return x + %s\nend\n\nreturn %s\n"):format(
    name, name, kind, kind, add, name)
end

--- `app/b.tl`, whose `value` calls that of the module `on`; `tail` ends its file.
local function above(on: string, tail: string): string
  return ("local on = require(\"%s\")\n\nlocal record b end\n\n--- Calls `on`.\nfunction b.value(x: integer): integer\n" ..
    "  return on.value(x)\nend\n\nreturn b\n%s"):format(on, tail)
end

--- The project's test, which wants `value` of 1 and what `data.txt` holds.
local function tested(value: string, data: string): string
  return ("local Fs = require(\"cosmic.fs\")\nlocal Test = require(\"cosmic.test\")\nlocal b = require(\"app.b\")\n\n" ..
    "Test.policy{ grants = { { path = \"data.txt\", letters = \"r\" } } }\n\n" ..
    "local function test_value()\n  assert(b.value(1) == %s, \"value \" .. tostring(b.value(1)))\nend\n\n" ..
    "local function test_data()\n  assert(Fs.read(\"data.txt\") == \"%s\\n\", \"other data\")\nend\n"):format(value, data)
end

--- One file of the project, and what an edit may leave in it. The first
--- is what it starts with; those of one size are edits that a size misses.
local record File
  path: string
  texts: {string}
end

local FILES <const>: {File} = {
  { path = "app/a.tl", texts = {
    module("a", "1", "integer"), module("a", "2", "integer"),
    -- A fault of its own, and a type that is a fault in `app/b.tl`.
    module("a", "z", "integer"), module("a", "1", "string "), module("a", "1", "number"),
    -- A layout and a link to put right, and a text that does not parse.
    module("a", "1", "integer") .. "\n\n", "--- See [`app.c`].\n" .. module("a", "1", "integer"), "local a = \n" } },
  { path = "app/b.tl", texts = { above("app.a", ""), above("app.c", ""), above("app.a", "-- a comment\n"),
    above("app.a", "  -- a comment\n") } },
  { path = "app/c.tl", texts = { module("c", "1", "integer"), module("c", "2", "integer"), module("c", "z", "integer") } },
  { path = "app/b_test.tl", texts = { tested("2", "one"), tested("3", "one"), tested("2", "two") } },
  { path = "data.txt", texts = { "one\n", "two\n" } },
  { path = "README.md", texts = { "# Project\n\nSee [a](app/a.tl).\n", "# Project\n\nSee [c](app/c.tl).\n",
    "# Project\n\nSee [d](app/d.tl).\n", "# Project\n\nSee [it](#project).\n", "# Another\n\nSee [it](#project).\n" } },
}

--- One edit: of a file, or of where the project is.
local enum Edit
  "write"
  "write and keep the date"
  "touch"
  "delete"
  "move away"
  "make it a directory"
  "rename over"
  "move the project"
end

local EDITS <const>: {Edit} = { "write", "write", "write", "write and keep the date", "write and keep the date",
  "touch", "delete", "move away", "make it a directory", "rename over", "move the project" }

--- What runs after an edit.
local VERBS <const>: {string} = { "check", "test" }

--- Each step is an edit, the file it is of, the number of the text or of the other file it takes, and the verb after it.
local function gen(src: Fuzz.Source): string
  local fields: mut {string} = {}
  local steps = 0
  while steps == 0 or Fuzz.more(src, steps, 6) do
    steps = steps + 1
    local file = Fuzz.pick(src, FILES)
    local edit = Fuzz.pick(src, EDITS)
    fields[#fields + 1] = edit
    fields[#fields + 1] = file.path
    fields[#fields + 1] = tostring(src:int(1, if edit == "rename over" then #FILES else #file.texts end))
    fields[#fields + 1] = Fuzz.pick(src, VERBS)
  end
  return Fuzz.pack(fields)
end

--- The project's file at `path`.
local function file_at(path: string): File
  for _, file in ipairs(FILES) do
    if file.path == path then return file end
  end
  error("no file " .. path)
end

--- Makes `edit` to `path` of the project in `root`.
local function change(root: string, edit: Edit, path: string, which: integer)
  local at = root .. "/" .. path
  local there = sys.lstat(at)
  if edit == "write" then
    assert(Fs.write(at, support.nth(file_at(path).texts, which)))
    assert(Fs.set_mtime(at, Clock.now_ns() // Clock.seconds(1)))
  elseif edit == "write and keep the date" then
    if there == nil then return end
    -- In place: the same inode, where [`Fs.write`] puts a new file there.
    local fd = assert(sys.open(at, sys.O_WRONLY | sys.O_TRUNC))
    assert(Fs.put(fd, support.nth(file_at(path).texts, which)))
    assert(Fs.close(fd))
    assert(Fs.set_mtime(at, there.mtime))
  elseif there == nil then
    return
  elseif edit == "touch" then
    assert(Fs.set_mtime(at, there.mtime + which))
  elseif edit == "delete" then
    assert(Fs.remove(at))
  elseif edit == "move away" then
    assert(Fs.mkdirs(root .. "/app/sub"))
    assert(Fs.rename(at, root .. "/app/sub/" .. path:gsub("^.*/", "")))
  elseif edit == "make it a directory" then
    -- The same module, by the directory's `init.tl`.
    local module_path = at:match("^(.*/app/%a)%.tl$")
    if module_path == nil then return end
    assert(Fs.mkdirs(module_path))
    assert(Fs.rename(at, module_path .. "/init.tl"))
  elseif edit == "rename over" then
    assert(Fs.rename(at, root .. "/" .. support.nth(FILES, which).path))
  end
end

--- Where a run's caches are: `build` holds its build directories, `shared` what checkouts share, or nil for a run
--- that has none.
local record Caches
  build: string
  shared?: string
end

--- The lines that say how a run went, as patterns, and the note on the links to symbols that a tree which does not
--- build leaves unchecked: it says what the last build left, and a new build directory has none.
local WORK <const>: {string} = { "^build: %d+ modules? %(", "^test: declared: workers run ",
  "^test: declared: %d+ ", "^test: time: ", "^test: running %d+/",
  "^test: shared verdicts: none of ", "^test: observed reads: ", "^check: note  links: ", "^  its directory is kept: " }

--- What `said`, the output of a run, holds of what it found: each line but those of [`WORK`], less its counts of the
--- tests that ran and stood, the time it took and a hint of what the docs of the last build hold.
local function found(said: string): string
  local lines: mut {string} = {}
  for line in said:gmatch("[^\n]+") do
    local works = false
    for _, pattern in ipairs(WORK) do
      works = works or line:find(pattern) ~= nil
    end
    if not works then
      lines[#lines + 1] = (line:gsub("; %d+ ran, .*$", ""):gsub(", %d+ ms.*$", ""):gsub(" %-%- see also in docs: .*$", ""))
    end
  end
  return table.concat(lines, "\n")
end

--- Labels what the run that printed `said` took from its caches.
local function label_reuse(said: string)
  if said:find("compiled, [1-9]%d* cached") ~= nil then Fuzz.label("compiles kept") end
  if said:find("of them taken from another checkout", 1, true) ~= nil then
    Fuzz.label("compiles shared")
  end
  if said:find("; %d+ ran, [1-9]%d* stood") ~= nil then Fuzz.label("tests stood") end
end

--- What `cosmic <verb>` says of the project in `root`: its exit status and what it [`found`].
local function answer(root: string, verb: string, caches: Caches): string
  local env = Test.environment()
  local shared = caches.shared
  env["COSMIC_BUILD_HOME"] = caches.build
  env["COSMIC_BUILD_CACHE"] = if shared ~= nil then shared .. "/compiles.db" else "0" end
  env["COSMIC_VERDICT_CACHE"] = if shared ~= nil then shared .. "/verdicts.db" else "0" end
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  local started = Test.cosmic({ verb }, { cwd = root, env = env, stdout = "capture", stderr = "stdout",
    process_group = true, timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  if shared ~= nil then label_reuse(ran.stdout or "") end
  return ("exit %s\n%s"):format(tostring(ran.code), found(ran.stdout or ""))
end

--- How many projects are made at a time, and how long after a write a file is one the tool knows again by what `lstat`
--- says of it ([`internal.build.work`]'s and [`internal.build.declared_key`]'s `settle_ns`): a project newer than that is
--- read whole by each run, so an edit that keeps a file's size and date would test nothing.
local POOL <const> = 16
local SETTLES <const> = Clock.ms(2200)

--- Hands out the project as it starts, a new one at each call: [`POOL`] of them are made in `dir` at once, so the wait
--- for them to settle is spent once.
local function projects(dir: string): function(string)
  local made, taken = 0, 0
  return function(to: string)
    if taken == made then
      for _ = 1, POOL do
        made = made + 1
        local root = dir .. "/" .. tostring(made)
        assert(Fs.mkdirs(root .. "/app"))
        for _, file in ipairs(FILES) do
          assert(Fs.write(root .. "/" .. file.path, support.nth(file.texts, 1)))
          -- A whole second, which an edit that keeps the date can put back exactly.
          assert(Fs.set_mtime(root .. "/" .. file.path, Clock.now_ns() // Clock.seconds(1) - 60))
        end
      end
      assert(Clock.sleep(SETTLES))
    end
    taken = taken + 1
    assert(Fs.rename(dir .. "/" .. tostring(taken), to))
  end
end

local function fuzz_the_caches_answer_as_a_run_with_none(tmp: string): Fuzz.Target
  tmp = assert(Fs.absolute(tmp))
  local deep = Env.get("FUZZ_SECONDS") ~= nil
  local told = false
  local take = projects(tmp .. "/projects")
  return Fuzz.target({
    name = "cache differential",
    gen = gen,
    max_iters = if deep then nil else PLAIN_ITERS end,
    check = function(input: string): boolean, string
      local base = tmp .. "/run"
      assert(Fs.remove_tree(base))
      local root = base .. "/first"
      local warm: Caches = { build = base .. "/build", shared = base .. "/shared" }
      assert(Fs.mkdirs(base .. "/shared"))
      take(root)
      for _, verb in ipairs(VERBS) do
        answer(root, verb, warm)
      end
      local fields = Fuzz.unpack(input)
      for i = 1, #fields, 4 do
        local edit = support.nth(fields, i)
        if edit == "move the project" then
          local to = if root == base .. "/first" then base .. "/second" else base .. "/first" end
          assert(Fs.rename(root, to))
          root = to
        end
        for _, known in ipairs(EDITS) do
          if known == edit then
            change(root, known, support.nth(fields, i + 1), math.tointeger(tonumber(fields[i + 2])) or 1)
            break
          end
        end
        answer(root, support.nth(fields, i + 3), warm)
      end
      for _, verb in ipairs(VERBS) do
        local cached = answer(root, verb, warm)
        local fresh = answer(root, verb, { build = base .. "/fresh-" .. verb })
        Fuzz.label(verb .. (if fresh:sub(1, 7) == "exit 0\n" then " passed" else " failed" end))
        if cached ~= fresh then
          local why = ("%s with its caches said\n%s\nand with none\n%s"):format(verb, cached, fresh)
          -- Said at once: an input costs seconds, so the test's time may end before the input is shrunk and reported.
          if not told then print(table.concat(fields, " ") .. "\n" .. why) end
          told = true
          return false, why
        end
      end
      return true, ""
    end,
    -- The few inputs of a run that is not deep may miss one, whatever its seed.
    requires = if deep then { "check passed", "check failed", "test passed", "test failed", "compiles kept",
      "compiles shared", "tests stood" } else {} end,
  })
end
