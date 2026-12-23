--- The case of internal/build/fix/fix_test.tl that runs `cosmic fix` on a
--- project of its own that no build has been made of: what its links
--- name must not turn on whether a `cosmic test` ran first. It declares
--- `tool` because it starts this program.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local String = require("cosmic.string")
local Clock = require("cosmic.clock")

--- The program itself, which its test starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function check(root: string): string
  local started = Test.cosmic({ "check" }, { cwd = root,
    stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(not result.ok, result.stdout)
  local out: mut {string} = {}
  for line in String.lines(assert(result.stdout)) do
    if line:find(": link: ", 1, true) ~= nil then out[#out + 1] = line end
  end
  return table.concat(out, "\n")
end

--- A project with no `o/` yet: `cosmic check` builds it before reading
--- what a link names, so a link through a module's alias resolves and
--- a plain span naming one of its symbols would link, as a check after
--- that build says too.
local function test_fix_links_alike_before_and_after_a_build(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", "local record other\nend\n\n--- Answers one.\n" ..
      "function other.thing(): integer\n  return 1\nend\n\nreturn other\n"))
  assert(Fs.write(root .. "/a.tl", 'local Other = require("other")\n\n' ..
      "--- Two, from [`Other.thing`] and `Other.thing`.\n" ..
      "local function two(): integer\n  return Other.thing() + 1\nend\n\nreturn two\n"))
  local want = "check: FAIL  a.tl:3: link: `Other.thing` would link to other.thing"
  local fresh = check(root)
  assert(fresh == want, "fresh:\n" .. fresh)
  local built = check(root)
  assert(built == want, "built:\n" .. built)
end

--- A project whose build fails (a type error in one file) still checks
--- a link through an alias to a standard library module: one the
--- module lacks fails, though the project's own symbols are unknown.
local function test_a_failed_build_still_checks_a_standard_librarys_members(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", 'local Fs = require("cosmic.fs")\n\n--- Reads with [`Fs.nosuch`].\n' ..
      'local function f(): string return (Fs.read("x")) end\n\nreturn f\n'))
  assert(Fs.write(root .. "/b.tl", 'local x: integer = "no"\n\nreturn x\n'))
  local found = check(root)
  assert(found == "check: FAIL  a.tl:3: link: Fs.nosuch does not resolve (cosmic.fs has no nosuch)",
    found)
end

--- The lines of `cosmic check` of `paths` in the project at `root` that name a link, and whether the run passed.
local function check_paths(root: string, paths: {string}): string, boolean
  local args: mut {string} = { "check" }
  for _, path in ipairs(paths) do
    args[#args + 1] = path
  end
  local started = Test.cosmic(args, { cwd = root, stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local out: mut {string} = {}
  for line in String.lines(assert(result.stdout)) do
    if line:find(": link: ", 1, true) ~= nil then out[#out + 1] = line end
  end
  return table.concat(out, "\n"), result.ok
end

--- A run over some paths that built the project afresh reads what a link names from that build as it stands, with no
--- restamp of it (the run's `ctx.fresh`): a symbol renamed in another file since the last build, which the named file's
--- link still names, fails the next run, and naming it again passes.
local function test_a_fresh_build_reads_the_links_as_the_tree_stands(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local function other(name: string)
    assert(Fs.write(root .. "/other.tl", "local record other\nend\n\n--- Answers one.\n" ..
        "function other.one(): integer\n  return 1\nend\n\n--- Answers two.\n" ..
        "function other." .. name .. "(): integer\n  return 2\nend\n\nreturn other\n"))
  end
  local function a(name: string)
    assert(Fs.write(root .. "/a.tl", 'local Other = require("other")\n\n' ..
        "--- Two, as [`Other." .. name .. "`] answers.\n" ..
        "local function two(): integer\n  return Other.one() + 1\nend\n\nreturn two\n"))
  end
  other("thing")
  a("thing")
  local first, first_ok = check_paths(root, { "a.tl" })
  assert(first_ok and first == "", "built:\n" .. first)
  other("thang")
  local renamed, renamed_ok = check_paths(root, { "a.tl" })
  assert(not renamed_ok, "a link to a renamed symbol passed")
  assert(renamed:find("a.tl:3: link: ", 1, true) ~= nil and renamed:find("Other.thing", 1, true) ~= nil,
    "renamed:\n" .. renamed)
  a("thang")
  local mended, mended_ok = check_paths(root, { "a.tl" })
  assert(mended_ok and mended == "", "mended:\n" .. mended)
end

--- A run of `cosmic fix` over a project that does not build links no plain span: the symbols are the last build's.
local function test_fix_links_nothing_while_the_tree_does_not_build(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", "local record other\nend\n\n--- Answers one.\n" ..
      "function other.thing(): integer\n  return 1\nend\n\nreturn other\n"))
  local text = 'local Other = require("other")\n\n--- Two, from `Other.thing`.\n' ..
    "local function two(): integer\n  return Other.thing() + 1\nend\n\nreturn two\n"
  assert(Fs.write(root .. "/a.tl", text))
  local first = check(root)
  assert(first:find("would link", 1, true) ~= nil, first)
  assert(Fs.write(root .. "/b.tl", 'local x: integer = "no"\n\nreturn x\n'))
  -- A path's link needs no symbol, and is held back too, whichever file is read first.
  local path_text = "--- Kept in `doc/x.md`.\nlocal x = 1\n\nreturn x\n"
  assert(Fs.mkdirs(root .. "/doc"))
  assert(Fs.write(root .. "/doc/x.md", "# x\n"))
  assert(Fs.write(root .. "/c.tl", path_text))
  local readme = "# p\n\nSee [`other.thing`].\n"
  assert(Fs.write(root .. "/README.md", readme))
  local started = Test.cosmic({ "fix", "c.tl", "README.md", "a.tl" }, { cwd = root,
    stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local out = assert(result.stdout)
  assert(not result.ok, out)
  assert(out:find("2 plain references not linked: the tree does not build", 1, true) ~= nil, out)
  assert(out:find("the definitions of 1 Markdown file not rewritten", 1, true) ~= nil, out)
  assert(Fs.read(root .. "/a.tl") == text, out)
  assert(Fs.read(root .. "/c.tl") == path_text, out)
  assert(Fs.read(root .. "/README.md") == readme, out)
end
