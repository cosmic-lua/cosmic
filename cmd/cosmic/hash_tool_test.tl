--- `cosmic hash` run as this program: real standard input, the absence of
--- a summary, its exit statuses, and a file streamed from disk.
--- These start this program, so they need `tool`; the digests
--- themselves are in `hash_test.tl`.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local tool_fixture = require("internal.build.tool_fixture")

--- The program itself, which its tests start.
Test.policy{ cpu_features = true, profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local ABC <const> = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

local function test_it_reads_standard_input_and_prints_no_summary(tmp: string)
  local ran = tool_fixture.cosmic(tmp, { "hash", "-a", "sha256" }, "abc")
  assert(ran.code == 0, ran.err)
  assert(ran.out == ABC .. "  -\n" and ran.err == "", ran.out .. ran.err)
  local dash = tool_fixture.cosmic(tmp, { "hash", "-a", "unsafe-sha1", "-" }, "abc")
  assert(dash.out == "a9993e364706816aba3e25717850c26c9cd0d89d  -\n", dash.out)
end

--- `check` has a help page of its own, and `cosmic hash` with no words passes the dispatcher's check of its line.
local function test_check_has_its_own_help(tmp: string)
  local help = tool_fixture.cosmic(tmp, { "help", "hash", "check" })
  assert(help.code == 0 and help.out:find("usage: cosmic hash check [options] <sums|->\n", 1, true) == 1, help.out)
  assert(help.out:find("--quiet", 1, true) ~= nil and help.out:find("--json", 1, true) == nil, help.out)
  -- Through the binary, the spellings before `check` and `-a` point at them.
  local moved = tool_fixture.cosmic(tmp, { "hash", "--check", "sums" })
  assert(moved.code == 2 and moved.err:find("`cosmic hash check <sums>` checks a sums file", 1, true) ~= nil, moved.err)
  local switch = tool_fixture.cosmic(tmp, { "hash", "--sha512" }, "abc")
  assert(switch.code == 2 and switch.err:find("name the algorithm with -a sha512", 1, true) ~= nil, switch.err)
  local broken = tool_fixture.cosmic(tmp, { "hash", "--md5" }, "abc")
  assert(broken.code == 2 and broken.err:find("name the algorithm with -a unsafe-md5", 1, true) ~= nil, broken.err)
end

local function test_check_exits_5_on_a_missing_file_and_2_on_a_usage_error(tmp: string)
  assert(Fs.write(tmp .. "/a", "abc"))
  assert(Fs.write(tmp .. "/sums", ABC .. "  a\n" .. ABC .. "  b\n"))
  local checked = tool_fixture.cosmic(tmp, { "hash", "check", "sums" })
  assert(checked.code == 5, checked.code)
  assert(checked.out == "a: OK\nb: FAILED open or read\n", checked.out)
  assert(not checked.err:find("hash: FAIL", 1, true), checked.err)
  local usage = tool_fixture.cosmic(tmp, { "hash", "-a", "nope", "a" })
  assert(usage.code == 2 and usage.out == "", usage.out)
  assert(not usage.err:find("hash: FAIL", 1, true), usage.err)
end

--- A file of 16 MiB, hashed from disk.
local function test_a_large_file_streams(tmp: string)
  local chunk = string.rep("x", 1 << 20)
  local writer = (assert(Stream.create(tmp .. "/big")))
  for _ = 1, 16 do
    assert(writer:write(chunk))
  end
  assert(writer:close())
  local ran = tool_fixture.cosmic(tmp, { "hash", "-a", "unsafe-md5", "big" })
  assert(ran.code == 0, ran.err)
  local expected = (assert(Stream.hashing("unsafe-md5")))
  for _ = 1, 16 do
    assert(expected:write(chunk))
  end
  local raw = expected:digest()
  local hex = Codec.hex(raw as string) -- checked: cast_refused
  assert(ran.out == hex .. "  big\n", ran.out)
end

--- Help reads the store's docs, which a test not declaring `store` is not
--- given, and one that does runs again on every edit to the tree; so it
--- is here, with the tests that start the program, not in-process.
local function test_help_names_the_verb_and_its_options(tmp: string)
  local ran = tool_fixture.cosmic(tmp, { "hash", "--help" })
  assert(ran.code == 0, ran.err)
  assert(ran.out:find("cosmic hash", 1, true) and ran.out:find("--hmac-file", 1, true), ran.out)
end

--- `hash` runs where it is started and writes JSON only with `--json`: a run of it loads neither the module that
--- finds a tree's root ([`cmd.cosmic.tree_root`]) nor [`cosmic.json`], which a command line pays for at its start.
local function test_a_hash_loads_no_tree_root_and_no_json(tmp: string)
  local Child = require("cosmic.child")
  local Clock = require("cosmic.clock")
  assert(Fs.write(tmp .. "/a", "abc"))
  local env = Test.environment()
  env["COSMIC_PROFILE"] = tmp .. "/prof"
  local started = Test.cosmic({ "hash", "-a", "sha256", "a" }, { env = env, cwd = tmp, stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok and r.stdout == ABC .. "  a\n", tostring(r.stdout) .. tostring(r.stderr))
  local loaded = tool_fixture.loaded(tmp .. "/prof")
  assert(loaded["cmd.cosmic.hash"] == true, "the run's profile names no load of cmd.cosmic.hash")
  for _, name in ipairs({ "cmd.cosmic.tree_root", "cosmic.json" }) do
    assert(loaded[name] ~= true, "hash loaded " .. name)
  end
end
