--- `cmd.cosmic.invoke`: a command line run in this process as the binary
--- would run it. A run that reads the store beyond this closure -- a
--- verb over every module's docs, the databases it searches -- is
--- cmd/cosmic/invoke_store_test.tl's.

local Failure = require("cosmic.failure")
local Store = require("cosmic.store")
local invoke = require("cmd.cosmic.invoke")
local sys = require("cosmic.sys")
-- The `-e` chunks below require it, which the checker types from its text: named here, the pure store keeps it.
local type _proc = require("cosmic.proc")
-- The catalog of withheld globals the entry loads: named by type only, so the store keeps it and nothing here loads it.
local type _removed = require("cosmic.removed")
local Fs = require("cosmic.fs")

--- What a verb writes -- `print`'s C included -- and what it exits with
--- come back as a started binary's would.
local function test_a_run_captures_what_it_writes_and_exits_with(tmp: string)
  local result = invoke.run({ "-e", "print('out') return 3" }, { cwd = tmp })
  assert(result.code == 3, result.stderr)
  assert(result.stdout == "out\n", result.stdout)
  assert(result.stderr == "", result.stderr)
end

--- `print` shows a plain table (a record, a list) as JSON, not its address; a table with a `__tostring` as that
--- says, and one JSON cannot say (it holds a function) as `tostring` gives it. `tostring` keeps the address.
local function test_print_shows_a_plain_table_as_json(tmp: string)
  local result = invoke.run({ "-e", "local none: {string: integer} = {} " ..
      "print({ a = 1, b = { 'x', 'y' } }, none, 2) print({ { k = 'v' } }) " ..
      "print(Regex.compile('a')!) print({ f = print }) print(tostring({ k = 1 }):sub(1, 9))" }, { cwd = tmp })
  assert(result.code == 0, result.stderr)
  local lines: mut {string} = {}
  for line in result.stdout:gmatch("[^\n]*\n") do
    lines[#lines + 1] = line
  end
  assert(lines[1] == '{ "a": 1, "b": ["x", "y"] }\t{}\t2\n', result.stdout)
  assert(lines[2] == '[ {"k": "v"} ]\n', result.stdout)
  assert(lines[3] == "Regex.Pattern /a/\n", result.stdout)
  assert(lines[4]!:find("^table: 0x") ~= nil and lines[5] == "table: 0x\n", result.stdout)
  -- A table reached many times over is past the limit, and one that holds itself has no end: each is its address.
  local wide = invoke.run({ "-e", "local record N kids: {N} end local t: N = { kids = {} } " ..
      "for _ = 1, 30 do t = { kids = { t, t } } end print(t) " ..
      "local record L mut self?: L end local loop: L = {} loop.self = loop print(loop)" }, { cwd = tmp })
  assert(wide.code == 0, wide.stderr)
  assert(wide.stdout:find("^table: 0x%x+\ntable: 0x%x+\n$") ~= nil, wide.stdout)
end

--- A command line only a process of its own can run raises to the
--- caller and leaves everything as it found it. A file run raises before
--- anything runs. A call that would end the process raises once
--- everything is put back, even when the verb catches it.
local function test_what_only_a_process_can_do_raises(tmp: string)
  local exit, execve, attach = sys.exit, sys.execve, Store.attach
  local here = assert(sys.getcwd())
  --- Whether [`invoke.run`] raised, and what it raised or, where it did not, what it returned: a result's `tostring` is a
  --- table's address, which says nothing of why the call did not raise.
  local function attempt(args: {string}): boolean, string
    local answered: mut {invoke.Result} = {}
    local ok, trouble = pcall(function() answered[1] = invoke.run(args, { cwd = tmp }) end)
    if ok then
      local result = assert(answered[1])
      return false, "invoke.run did not raise; it answered code " .. tostring(result.code) ..
        ", stderr " .. string.format("%q", result.stderr)
    end
    return true, tostring(trouble)
  end
  local raised, trouble = attempt({ "-e", "require('cosmic.proc').exit(0)" })
  assert(raised and trouble:find("called sys.exit", 1, true) ~= nil, trouble)
  local swallowed, why = attempt({ "-e", "local _, _ = pcall(require('cosmic.proc').exit, 0)" })
  assert(swallowed and why:find("called sys.exit", 1, true) ~= nil, why)
  local file, file_trouble = attempt({ "main.tl" })
  assert(file and file_trouble:find("runs a file", 1, true) ~= nil, file_trouble)
  assert(Fs.mkdirs(tmp .. "/tool"))
  assert(Fs.write(tmp .. "/tool/main.tl", "return 0\n"))
  local folder, folder_trouble = attempt({ "tool" })
  assert(folder and folder_trouble:find("runs a file", 1, true) ~= nil, folder_trouble)
  assert(sys.exit == exit and sys.execve == execve and Store.attach == attach)
  assert(sys.getcwd() == here)
  local again = invoke.run({ "-e", "print('after')" }, { cwd = tmp })
  assert(again.stdout == "after\n", again.stdout)
end

--- An uncaught error ends the run as it ends the binary: its message on
--- stderr after `cosmic: `, its text for one with a `__tostring`, or `failed` for one with neither, then where it was
--- raised, and exit 1.
local function test_an_uncaught_error_exits_1(tmp: string)
  local result = invoke.run({ "-e", "error('boom', 0)" }, { cwd = tmp })
  assert(result.code == 1, result.stdout)
  assert(result.stderr == "cosmic: boom\ncosmic: at -e:1\n", result.stderr)
  local table_error = invoke.run({ "-e", "local value: {string:string} = {} error(value)" }, { cwd = tmp })
  assert(table_error.code == 1 and table_error.stderr == "cosmic: failed\ncosmic: at -e:1\n",
    table_error.stderr)
  -- A failure is reported by its text, as the binary reports it; cosmic.failure, required above, is in the store.
  local failure = invoke.run({ "-e", "error(require('cosmic.failure').new('gone', 'a.conf'))" }, { cwd = tmp })
  assert(failure.code == 1 and failure.stderr == "cosmic: " .. tostring(Failure.new("gone", "a.conf")) ..
      "\ncosmic: at -e:1\n",
    failure.stderr)
  local number_error = invoke.run({ "-e", "error(42)" }, { cwd = tmp })
  assert(number_error.code == 1 and number_error.stderr == "cosmic: 42\ncosmic: at -e:1\n",
    number_error.stderr)
end

--- A chunk of `-e` is refused a withheld global as a file is, with what to use instead: the entry loads the catalog
--- before it runs `-e`, as before a file.
local function test_eval_names_what_replaces_a_withheld_global(tmp: string)
  -- Run in this process, so a verb an earlier test sent through the entry would have loaded the catalog already.
  assert(package.loaded["cosmic.removed"] == nil, "the catalog is loaded before -e runs, so this tests nothing")
  local result = invoke.run({ "-e", "print(os.getenv('X'))" }, { cwd = tmp })
  assert(result.code ~= 0 and result.stderr:find("os.getenv is not available: use Env.get(name)", 1, true) ~= nil,
    result.stderr)
  local required = invoke.run({ "-e", "local io = require('io') print(io)" }, { cwd = tmp })
  assert(required.code ~= 0 and required.stderr:find("use it directly", 1, true) == nil and
      required.stderr:find("files are cosmic.fs", 1, true) ~= nil, required.stderr)
end
