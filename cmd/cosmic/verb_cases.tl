--- Test tables that cmd/cosmic/verbs_test.tl and cmd/cosmic/verbs_tool_test.tl hold every verb in [`cmd.cosmic.cli`]
--- to. They cover the verbs exempt from pass, fail and refusal cases, a command line with one argument too many for
--- each verb, and a passing and a failing command line for each. Keeping these tables in one place lets the test that
--- classifies every verb and the tests that run each verb share them.

local verb_list = require("cmd.cosmic.verb_list")

local record verb_cases
  --- One command line that passes and one that fails, each run in `tree` unless it names another directory. A string
  --- in `fail` explains a failure that no command line can cause.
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

--- The verbs exempt from pass, fail and refusal cases, each with its reason:
--- - `run`, `standalone` and `eval`: words after the file belong to the program, so these verbs refuse no options or
---   arguments and their output is the program's.
--- - `version`: prints only one line (tested by cmd/cosmic/version_tool_test.tl).
--- - Every listed verb that is `bare` (cmd/cosmic/verb_spec.tl). A bare verb refuses options and arguments (tested in
---   its own test), but its standard output is the requested value. Its reason is its spec's `passthrough`.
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
  check = "takes any number of paths",
  fix = "takes any number of paths",
  build = "takes any number of paths",
  docs = "takes any number of words to search for",
  uses = "takes a symbol and any number of paths",
  todos = "takes any number of paths and words",
  sql = { "sql", "SELECT 1", "SELECT 2" },
  help = { "help", "test", "fix" },
  bom = { "bom", "list", "a", "b" },
  pack = { "pack", "a", "b" },
}

--- Returns each verb's passing and failing command lines. The `pack` case reads the vendored CA bundle at `bundle`
--- with no network.
function verb_cases.cases(bundle: string): {string:verb_cases.Case}
  return {
    test = { pass = { "test", "good" }, fail = { "test", "bad" } },
    check = { pass = { "check", "good" }, fail = { "check", "messy.tl" } },
    fix = { pass = { "fix", "good" }, fail = { "fix", "messy.tl" } },
    build = { pass = { "build" }, fail = { "build" }, fail_in = "broken", fail_code = 4 },
    docs = { pass = { "docs", "Fs.read" }, fail = { "docs", "zzqqx_nothing_named" } },
    uses = { pass = { "uses", "Fs.read" }, fail = { "uses", "zzqqx_nothing_named" } },
    todos = { pass = { "todos", "list" }, fail = { "todos", "list", "zzqqx_nothing_named" } },
    sql = { pass = { "sql", "SELECT 1" }, fail = { "sql", "SELECT * FROM zzqqx_no_table" }, fail_code = 5 },
    help = { pass = { "help" }, fail = "help has nothing to fail on but its command line" },
    bom = { pass = { "bom" }, fail = { "bom", "cyclonedx", "-o", "no/such/directory/bom.json" }, fail_code = 5 },
    pack = { pass = { "pack", "-o", "out", "--cacert", bundle },
      fail = { "pack", "no/such/binary" }, fail_code = 5 },
  }
end

return verb_cases
