--- `cosmic compile --pack` and a run that takes its programs from the file that `COSMIC_COMPILED` names, run as this program.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local tool_fixture = require("internal.build.tool_fixture")

--- A pack needs the boot hash, which only the projection records.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" } } }

--- Runs cosmic with no compile cache, in `cwd`. `more` are its other variables.
local function run(cwd: string, words: {string}, more?: {string: string}): Child.Result
  local started = Test.cosmic(words, { env = more or {}, cwd = cwd, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  return assert(Child.run(started.argv, started.options))
end

--- Writes a program with a module, and one without.
local function programs(tmp: string)
  assert(Fs.mkdirs(tmp .. "/app"))
  assert(Fs.mkdirs(tmp .. "/lib"))
  assert(Fs.write(tmp .. "/lib/word.tl", "local record Word\n  text: string\nend\nWord.text = \"packed\"\nreturn Word\n"))
  assert(Fs.write(tmp .. "/app/main.tl", "local Word = require(\"lib.word\")\nprint(Word.text)\n"))
  assert(Fs.write(tmp .. "/alone.tl", "print(\"alone\")\n"))
end

local function test_a_run_takes_its_program_from_the_pack(tmp: string)
  programs(tmp)
  local made = run(tmp, { "compile", "--pack", "programs", "app/main.tl", "alone.tl" })
  assert(made.ok and made.stdout == "" and made.stderr == "", made.stderr)
  -- Returns whether a run of `file` in `cwd`, which prints `out`, loaded the checker.
  local function checks(what: string, file: string, out: string, pack?: string): boolean, string
    local profile = tmp .. "/prof-" .. what
    local ran = run(tmp, { file }, { COSMIC_PROFILE = profile, COSMIC_COMPILED = pack or (tmp .. "/programs") })
    assert(ran.ok and ran.stdout == out, tostring(ran.stdout) .. tostring(ran.stderr))
    return tool_fixture.loaded(profile)["lang.alone"] == true, ran.stderr or ""
  end
  assert(not checks("module", "app/main.tl", "packed\n"))
  assert(not checks("alone", "alone.tl", "alone\n"))
  -- A program that changed is compiled, and so is one whose module changed. Neither is a fault of the pack.
  assert(Fs.write(tmp .. "/lib/word.tl", "local record Word\n  text: string\nend\nWord.text = \"new\"\nreturn Word\n"))
  local checked, says = checks("changed", "app/main.tl", "new\n")
  assert(checked and says == "", says)
  -- A run says why it cannot use a pack, and goes on.
  local text = assert(Fs.read(tmp .. "/programs"))
  assert(Fs.write(tmp .. "/other", (text:gsub("programs %x", "programs x", 1))))
  assert(Fs.write(tmp .. "/none", "a\n\nb"))
  assert(Fs.write(tmp .. "/cut", text:sub(1, assert(text:find("\n\n", 1, true)) + 2)))
  for name, why in pairs({ other = "another cosmic", none = "is not a file that", missing = "missing", cut = "ends early" }) do
    checked, says = checks(name, "alone.tl", "alone\n", tmp .. "/" .. name)
    assert(checked and says:find("COSMIC_COMPILED: ", 1, true) ~= nil and says:find(why, 1, true) ~= nil, says)
  end
end

local function test_a_pack_has_no_program_with_an_error(tmp: string)
  assert(Fs.write(tmp .. "/bad.tl", "local n: integer = \"a\"\nprint(n)\n"))
  local ran = run(tmp, { "compile", "--pack", "programs", "bad.tl" })
  assert(ran.code == 4 and (ran.stderr or ""):find("bad.tl:1:", 1, true) ~= nil, ran.stderr)
  assert(not assert(Fs.status(tmp .. "/programs")).exists)
  assert(run(tmp, { "compile", "--pack", "programs", "-o", "out", "bad.tl" }).code == 2)
end
