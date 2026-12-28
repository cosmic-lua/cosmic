--- The `-e` and `-` verbs: run a Teal chunk against this binary's standard library.

local exit_status = require("internal.build.exit_status")
local logger = require("internal.build.logger")
local type standalone_type = require("internal.build.standalone")
local log = logger.log

local record eval
end

--- Runs `cosmic -e <chunk> [args...]`, executing `chunk` as the body of a Teal file against this binary's standard
--- library, with no tree required. [`internal.build.standalone`] parses, checks and compiles the chunk, keeping a
--- clean compile as it keeps a file's. Checking is as strict as a tree build, except unused names and `c and x or y`
--- (which a file refuses) are allowed. If the checker refuses the chunk, it does not run and exits 4
--- ([`exit_status.uncompiled`]) with the checker's messages. Nothing is bound for the chunk. It loads modules with
--- literal `require("cosmic.json")` calls, as a file does. It may require the standard library, the tool's own
--- modules, and the working directory's tree modules as a file at its root does ([`standalone.compile_nearby`]). The
--- arguments after the chunk become `...` (each a `string?`) and `arg`, set as in a file run. The return value sets
--- the exit code as in a file run (see internal/build/exit_status.tl). As an exception, a returned table or
--- [`Json.null`] is printed as JSON and exits 0, or exits 5 if it could not be written. `argv` is the whole command
--- line, with `-e` at slot 1. `name` is how messages refer to the chunk: "-e", or "stdin" for `cosmic -`.
function eval.run(argv: {string}, name?: string): integer
  local chunk = argv[2]
  if chunk == nil then
    log:complain("usage: cosmic -e '<chunk>' [args...]")
    return 2
  end
  require("cmd.cosmic.stale").say_if_stale()
  local type importer = require("internal.build.importer")
  local outcome: importer.Outcome = { refused = false }
  -- Set `arg` as a file run does (`arg[0]` is the chunk name, `arg[1]...` match `...`) before loading the chunk. A
  -- chunk that requires tree modules gets its own globals, copied at load time.
  require("internal.build.standalone").set_arg(argv, name or "-e")
  -- A chunk that requires a module of the working directory's tree is checked as a file at its root is.
  local loaded: standalone_type.Main?
  local trouble = ""
  if require("internal.build.chunk_requires").required({ "." }, chunk) then
    loaded, trouble = require("internal.build.standalone").compile_nearby(name or "-e", chunk, outcome)
  else
    loaded, trouble = require("internal.build.standalone").compile(name or "-e", chunk, nil, true, outcome)
  end
  if loaded == nil then
    local Fs = require("cosmic.fs")
    local _, _ = Fs.stderr:write(require("cosmic.terminal_text").lines(trouble) .. "\n")
    log:complain((name or "-e") .. " runs its chunk as Teal, checked: see `cosmic help -e`")
    return if outcome.refused then exit_status.uncompiled else 5 end
  end
  local arguments: mut {string} = {}
  local slot = 3
  local given = argv[slot]
  while given ~= nil do
    arguments[#arguments + 1] = given
    slot = slot + 1
    given = argv[slot]
  end
  local returned = require("internal.build.standalone").call(loaded, table.unpack(arguments))
  -- A table is a result, not an exit status: print it as JSON, as an agent's snippet returns data. A status (nil, a
  -- number or a string) does not load JSON.
  if not (returned == nil or returned is number or returned is string) then
    local Json = require("cosmic.json")
    if returned is table or returned == Json.null then
      local text, why = Json.encode_any(returned)
      if text == nil then
        log:complain((name or "-e") .. " returned a table that is not JSON: " .. tostring(why))
        return 2
      end
      log:say(text)
      return logger.verdict(name or "-e", 0)
    end
  end
  return exit_status.of(name or "-e", returned)
end

return eval
