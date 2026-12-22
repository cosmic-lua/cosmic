--- The tables every verb [`cmd.cosmic.cli`] names is held to by
--- cmd/cosmic/verbs_test.tl and cmd/cosmic/verbs_tool_test.tl: the verbs held to no
--- pass, fail and refusal cases, one argument too many for each, and a command
--- line that passes and one that fails. Test support, kept in one place
--- so the test that classifies every verb and the tests that run each
--- one read the same tables.

local verb_list = require("cmd.cosmic.verb_list")

local record verb_cases
  --- One command line that passes and one that fails, each run in `tree`
  --- unless it names another directory; a string for a failure no command
  --- line can bring about.
  record Case
    pass: {string}
    fail: {string} | string
    fail_in?: string
    --- The exit code of the failure, 1 where not given.
    fail_code?: integer
  end

  mut passthrough: mut {string:string}
  mut surplus: {string:{string} | string}
end

--- The verbs held to no pass, fail and refusal cases, each with its reason:
--- - `run`, `standalone` and `eval`, whose words after the file are the
---   program's own, so no option or argument is theirs to refuse, and
---   whose output is the program's;
--- - `version`, whose one line is all it prints
---   (cmd/cosmic/version_tool_test.tl holds it);
--- - every listed verb that is `bare` (cmd/cosmic/verb_spec.tl). It does
---   refuse options and arguments, held to that in its own test, but its
---   standard output is the value asked for. Its reason is its spec's
---   `passthrough`.
verb_cases.passthrough = {
  run = "the words after the file are its program's argv",
  standalone = "the words after the file are its program's argv",
  eval = "the words after the chunk are its `...`",
  version = "it prints one line and no summary",
}
for _, spec in ipairs(verb_list.specs()) do
  local spec_passthrough = spec.passthrough
  if spec_passthrough ~= nil then
    verb_cases.passthrough[spec.name] = spec_passthrough
  end
end

--- A command line with one argument more than each verb takes, or why
--- the verb has none: it takes any number of words.
verb_cases.surplus = {
  test = "takes any number of selectors",
  fix = "takes any number of paths",
  build = "takes any number of paths",
  db = "takes any number of paths",
  docs = "takes any number of words to search for",
  uses = "takes a symbol and any number of paths",
  todos = "takes any number of paths and words",
  sql = { "sql", "SELECT 1", "SELECT 2" },
  help = { "help", "test", "fix" },
  bom = { "bom", "extra" },
  refresh = { "refresh", "-o", "out", "nosuch" },
  pack = { "pack", "a", "b" },
}

--- Each verb's passing and failing command lines, `refresh`'s reading
--- the vendored CA bundle at `bundle` with no network.
function verb_cases.cases(bundle: string): {string:verb_cases.Case}
  return {
    test = { pass = { "test", "good" }, fail = { "test", "bad" } },
    fix = { pass = { "fix", "--check", "good" }, fail = { "fix", "--check", "messy.tl" } },
    build = { pass = { "build" }, fail = { "build" }, fail_in = "broken", fail_code = 4 },
    db = { pass = { "db" }, fail = { "db" }, fail_in = "empty" },
    docs = { pass = { "docs", "Fs.read" }, fail = { "docs", "zzqqx_nothing_named" } },
    uses = { pass = { "uses", "Fs.read" }, fail = { "uses", "zzqqx_nothing_named" } },
    todos = { pass = { "todos", "list" }, fail = { "todos", "list", "zzqqx_nothing_named" } },
    sql = { pass = { "sql", "SELECT 1" }, fail = { "sql", "SELECT * FROM zzqqx_no_table" } },
    help = { pass = { "help" }, fail = "help has nothing to fail on but its command line" },
    bom = { pass = { "bom" }, fail = { "bom", "cyclonedx", "-o", "no/such/directory/bom.json" } },
    pack = { pass = { "pack" }, fail = { "pack", "no/such/binary" } },
    refresh = { pass = { "refresh", "-o", "out", "--cacert", bundle },
      fail = { "refresh", "-o", "out", "--cacert", "no/such/cacert.pem" } },
  }
end

return verb_cases
