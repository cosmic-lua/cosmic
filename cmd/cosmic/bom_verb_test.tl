--- `cosmic bom`, run in this process, over the running program's own
--- rows (internal/build/bom_test.tl holds what they are made from).

local Fs = require("cosmic.fs")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local invoke = require("cmd.cosmic.invoke")

--- The part of the `--json` document that this test reads.
local record Component
  name: string
end
local COMPONENT <const> = Shape.record_of("Component")
local record Document
  components: {Component}
end
local DOCUMENT <const> = Shape.record_of("Document")

--- The verb reads the program's own database through a handle
--- ([`Store.databases()`]), which reads every module's rows too.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

--- `cosmic bom` prints the running binary's own rows: each
--- component a line, `cyclonedx` a document naming the same components,
--- and `licenses` every notice.
local function test_the_verb_prints_the_binary_s_own_rows(tmp: string)
  local listed = invoke.run({ "bom" }, { cwd = tmp })
  assert(listed.code == 0, listed.stderr)
  assert(listed.stdout:find("\nlua %S+  MIT  %(%d+ patches%)\n") or listed.stdout:find("^lua %S+  MIT  %(%d+ patches%)\n"),
    listed.stdout)
  -- Data is what `cosmic pack --refresh` updates, and the line says so.
  assert(listed.stdout:find("\ntzdata %S+  %S+  %(data: `cosmic pack %-%-refresh` updates it%)\n"), listed.stdout)
  assert(listed.stdout:find("\ncacert %S+  %S+  %(data: `cosmic pack %-%-refresh` updates it%)\n"), listed.stdout)
  local path = tmp .. "/bom.json"
  local written = invoke.run({ "bom", "cyclonedx", "-o", path }, { cwd = tmp })
  assert(written.code == 0, written.stderr)
  local decoded, why = DOCUMENT:decode_into((assert(Fs.read(path))))
  assert(decoded ~= nil, tostring(why))
  local names: mut {string:boolean} = {}
  for _, component in ipairs(decoded.components) do
    names[component.name] = true
  end
  assert(names["lua"] == true and names["cares"] == true and names["musl"] == true, "the document names the components")
  local printed = invoke.run({ "bom", "cyclonedx" }, { cwd = tmp })
  assert(printed.code == 0 and printed.stdout == assert(Fs.read(path)), printed.stderr)
  local named = invoke.run({ "bom", "list" }, { cwd = tmp })
  assert(named.code == 0 and named.stdout == listed.stdout, named.stderr)
  local json = invoke.run({ "bom", "--json" }, { cwd = tmp })
  local _, lines = json.stdout:gsub("[^\n]+\n", "")
  local _, components = listed.stdout:gsub("[^\n]+\n", "")
  assert(json.code == 0 and lines == components and lines > 0, json.stderr)
  for line in json.stdout:gmatch("[^\n]+") do
    local component, line_why = COMPONENT:decode_into(line)
    assert(component ~= nil and names[component.name] == true, tostring(line_why) .. ": " .. line)
    if component.name == "lua" then
      assert(line:find('"license":"MIT","modified":[],"name":"lua","patched":["patch/lua/', 1, true) ~= nil, line)
    end
  end
  local late = invoke.run({ "bom", "--json", "licenses" }, { cwd = tmp })
  assert(late.code == 2 and late.stderr:find("name the command first", 1, true) ~= nil, late.stderr)
  local notices = invoke.run({ "bom", "licenses" }, { cwd = tmp })
  assert(notices.code == 0, notices.stderr)
  assert(notices.stdout:find("Lua.org, PUC-Rio", 1, true), "lua's notice is printed")
  assert(notices.stdout:find("== sqlite", 1, true), "a component with no notice is named")
end

--- A failure is complained about, and gets no summary that repeats it.
local function test_a_failure_says_why_and_no_summary(tmp: string)
  local failed = invoke.run({ "bom", "cyclonedx", "-o", tmp .. "/nowhere/bom.json" }, { cwd = tmp })
  assert(failed.code == 5 and failed.stdout == "", failed.stdout)
  assert(failed.stderr:find("^cosmic: bom: ") ~= nil and not failed.stderr:find("\nbom: "), failed.stderr)
end

--- A file `cosmic bom` cannot read is refused by its name. One that is missing and is spelled nearly as a
--- subcommand names the subcommand.
local function test_a_file_is_read_or_refused_by_name(tmp: string)
  local missing = invoke.run({ "bom", "licences" }, { cwd = tmp })
  assert(missing.code == 5 and missing.stderr:find("licences: ", 1, true) ~= nil and
      missing.stderr:find("did you mean licenses?", 1, true) ~= nil, missing.stderr)
  assert(Fs.write(tmp .. "/plain", ("no artifact\n"):rep(20)))
  for _, words in ipairs({ { "bom", "plain" }, { "bom", "licenses", "plain" } }) do
    local plain = invoke.run(words, { cwd = tmp })
    assert(plain.code == 5 and plain.stdout == "" and plain.stderr:find("bom: plain: ", 1, true) ~= nil, plain.stderr)
  end
  local two = invoke.run({ "bom", "list", "a", "b" }, { cwd = tmp })
  assert(two.code == 2 and two.stderr:find("takes one file, not b too", 1, true) ~= nil, two.stderr)
end
