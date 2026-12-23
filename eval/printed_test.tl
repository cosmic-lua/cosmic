--- Where printed text is counted: the sources of a snippet, and how its text is split between them.
local Printed = require("eval.printed")
local Test = require("cosmic.test")

Test.policy{}

local function sources(code: string): string
  return table.concat(Printed.sources(code), ",")
end

local function test_a_shell_commands_sources_are_its_programs()
  local function of(command: string): string
    return table.concat(Printed.of_command(command), ",")
  end
  assert(of("bin/cosmic test x_test.tl 2>&1 | tail -5") == "cosmic test,files")
  assert(of("cd work && git log") == "git" and of("sed -n 1,9p a.tl") == "files" and of("echo hi") == "other")
  assert(of("bin/cosmic-bootstrap docs cosmic.fs") == Printed.PINNED)
  assert(of("cd ~/.cache/cosmic/bootstrap && ./cosmic-* docs cosmic.fs") == Printed.PINNED)
  assert(of("grep -rn cosmic-bootstrap doc") == "files" and of("bin/cosmic-bootstrap --standalone x.tl") == "other")
end

local function test_a_snippets_sources_are_read_off_its_code()
  for code, wanted in pairs({
      ['print(Host.bash("bin/cosmic test cosmic/fs_test.tl").output)'] = "cosmic test",
      ['print(Host.bash("cosmic fix a.tl && cosmic test a_test.tl").output)'] = "cosmic fix,cosmic test",
      ['print(Host.bash("cosmic docs Fs.read | head -40").output)'] = "cosmic docs,files",
      ['print(Host.test({ "a_test.tl" }).output)'] = "cosmic test",
      ['print(Host.docs("cosmic.fs"))'] = "cosmic docs",
      ['print(Fs.read("cosmic/fs.tl")!)'] = "files",
      ['for _, l in ipairs(Shell.grep("x", { "a.tl" })!) do print(l.text) end'] = "files",
      ['print(Host.bash("git status --short").output)'] = "git",
      ['print(Host.bash([[sed -n 1,20p a.tl]]).output)'] = "files",
      ['print(Host.git_diff())'] = "git",
      -- A path, a module and a word that is no verb are not a verb's.
      ['local Fs = require("cosmic.fs") print("cosmic is here")'] = "other",
      -- Outside a command, a word is no program.
      ['print("cat")'] = "other",
  }) do
    assert(sources(code) == wanted, code .. ": " .. sources(code))
  end
end

local function test_a_text_is_split_between_its_sources_and_none_is_lost()
  local into: mut {string: integer} = {}
  Printed.add(into, "run", 'print(Host.bash("cosmic fix a.tl; cosmic test").output)', "12345")
  assert(into["cosmic fix"] == 3 and into["cosmic test"] == 2)
  Printed.add(into, "run", "print(Host.test())", "The checker refused the snippet, so it did not run:")
  assert(into["refusal"] == 51 and into["cosmic test"] == 2)
  Printed.add(into, "read", "", "abc")
  assert(into["read"] == 3)
end
