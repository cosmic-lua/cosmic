--- `cosmic codec` run as this program: real standard input and output,
--- no summary, exit 0 or 2, and a write to a closed descriptor.
--- These start this program, so they need `tool`; the coders themselves
--- are in `codec_test.tl`.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local tool_fixture = require("internal.build.tool_fixture")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_it_reads_standard_input_and_prints_no_summary(tmp: string)
  local enc = tool_fixture.cosmic(tmp, { "codec", "base64" }, "foobar")
  assert(enc.code == 0, enc.err)
  assert(enc.out == "Zm9vYmFy\n" and enc.err == "", enc.out .. enc.err)
  local dash = tool_fixture.cosmic(tmp, { "codec", "hex", "-" }, "\0\xff")
  assert(dash.code == 0 and dash.out == "00ff\n", dash.out)
  local dec = tool_fixture.cosmic(tmp, { "codec", "base64url", "-d" }, "AAH7__4A\n")
  assert(dec.code == 0 and dec.out == "\0\1\xfb\xff\xfe\0" and dec.err == "", dec.err)
end

local function test_a_file_is_read_and_a_bad_text_exits_5(tmp: string)
  local path = tmp .. "/in.txt"
  assert(Fs.write(path, "66 6f\n6f\n"))
  local ok = tool_fixture.cosmic(tmp, { "codec", "hex", "-d", path })
  assert(ok.code == 0 and ok.out == "foo" and ok.err == "", ok.err)
  local bad = tool_fixture.cosmic(tmp, { "codec", "hex", "-d" }, "66zz")
  assert(bad.code == 5 and bad.out == "", bad.out)
  assert(bad.err:find("cosmic: codec: standard input: byte 0x7a at offset 2", 1, true), bad.err)
  assert(not bad.err:find("FAIL", 1, true), bad.err)
  local usage = tool_fixture.cosmic(tmp, { "codec", "base32" }, "x")
  assert(usage.code == 2 and usage.out == "" and usage.err:find("no such encoding", 1, true) ~= nil, usage.err)
end

local function test_a_failed_standard_output_write_exits_5(tmp: string)
  -- /dev/full, where a write fails with ENOSPC, is Linux's, and every
  -- worker there is given it (internal.build.confine's `runtime_paths`): one
  -- without it, or a host that has none, is skipped.
  if not assert(Fs.status("/dev/full")).exists then
    Test.skip("this worker has no /dev/full")
    return
  end
  assert(Fs.write(tmp .. "/a.tl", "-- TO" .. "DO: tidy this\nlocal x = 1\nreturn x\n"))
  assert(Fs.write(tmp .. "/b.tl", "local   x = 1\nreturn x\n"))
  local env = Test.environment()
  env["ANTHROPIC_API_KEY"] = "k"
  for _, words in ipairs({ { "codec", "hex" }, { "bom" }, { "bom", "--json" }, { "bom", "licenses" },
      { "bom", "cyclonedx" }, { "docs", "cosmic.fs" }, { "docs", "--json", "cosmic.fs" },
      { "uses", "--json", "Fs.read" }, { "todos", "areas" }, { "todos", "list" }, { "pack" }, { "agent", "prompt" }, { "agent", "policy" },
      { "check", "--standalone", "b.tl" },
      { "help" }, { "--version" }, { "agent", "rpc", "--sandbox", "off" },
      { "-e", "return { 1 }" } }) do
    local full = assert(Fs.open_write("/dev/full")):release()
    local started = Test.cosmic(words, {
      cwd = tmp, stdout = full, stderr = "capture", input = "abc\n", env = env, timeout_ns = Clock.seconds(30),
    })
    local result = assert(Child.run(started.argv, started.options))
    assert(Fs.close(full))
    local line = table.concat(words, " ")
    -- A run that did not pass keeps its code, and says what was lost all the same.
    assert(result.code == (if words[1] == "check" then 1 else 5 end), line .. ": " .. tostring(result.code))
    assert((result.stderr or ""):find("cosmic: " .. words[1]! .. ": standard output: ", 1, true) ~= nil,
      line .. ": " .. tostring(result.stderr))
  end
end

local function test_help_names_the_verb_and_its_options(tmp: string)
  local ran = tool_fixture.cosmic(tmp, { "codec", "--help" })
  assert(ran.code == 0, ran.err)
  assert(ran.out:find("cosmic codec", 1, true) and ran.out:find("--wrap", 1, true), ran.out)
end
