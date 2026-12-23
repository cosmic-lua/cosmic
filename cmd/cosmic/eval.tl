--- The `-e` verb, and `-`'s: a chunk of Teal run against this binary's standard library.

local exit_status = require("internal.build.exit_status")
local logger = require("internal.build.logger")
local type standalone_type = require("internal.build.standalone")
local log = logger.log

local record eval
end

--- `cosmic -e <chunk> [args...]`: runs `chunk` as the body of a Teal file, against this binary's own standard
--- library, with no tree around it. The chunk is parsed, checked as strictly as a tree build checks (a warning
--- is refused with an error, but an unused name is let pass, as is a `c and x or y`, which a file is refused for) and compiled by [`internal.build.standalone`], which keeps a clean compile as it keeps a file's;
--- a chunk the checker refuses does not run, and exits 4 ([`exit_status.uncompiled`]) with the checker's own messages. It reaches the standard library as a file does, by
--- `require("cosmic.json")` with a literal name, and may require the tool's own modules too, which are the
--- tool's one-liner's to use, and the modules of the working directory's tree, as a file at its root does
--- ([`standalone.compile_nearby`]); nothing is bound for it. The words after it are its `...` (each a `string?`) and its `arg`, set as a file run sets it; what it
--- returns is the exit code as a file run's is -- see internal/build/exit_status.tl -- except a table or [`Json.null`], which is printed as
--- JSON and exits 0.
--- @param argv the whole command line, `-e` at slot 1
--- `name` is how messages name the chunk: "-e", or "stdin" for `cosmic -`.
function eval.run(argv: {string}, name?: string): integer
  local chunk = argv[2]
  if chunk == nil then
    log:complain("usage: cosmic -e '<chunk>' [args...]")
    return 2
  end
  require("cmd.cosmic.stale").say_if_stale()
  local type importer = require("internal.build.importer")
  local outcome: importer.Outcome = { refused = false }
  -- `arg` is what a file run sets: `arg[0]` names the chunk and `arg[1]...` are the words, the same as `...`. It is set
  -- before the chunk is loaded: one that requires a tree's modules has globals of its own, copied as it loads.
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
    local _, _ = Fs.put(Fs.stderr, require("internal.build.terminal_text").lines(trouble) .. "\n")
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
  -- A table is an answer, not a status: it is printed as JSON, as an agent's snippet hands back what it returns. A
  -- status (nothing, a number, text) loads no JSON.
  if not (returned == nil or returned is number or returned is string) then
    local Json = require("cosmic.json")
    if returned is table or returned == Json.null then
      local Fs = require("cosmic.fs")
      local text, why = Json.encode_any(returned)
      if text == nil then
        log:complain((name or "-e") .. " returned a table that is not JSON: " .. tostring(why))
        return 2
      end
      local _, _ = Fs.put(Fs.stdout, text .. "\n")
      return 0
    end
  end
  return exit_status.of(name or "-e", returned)
end

return eval
