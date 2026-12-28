--- Applies the checker's rewrites ([`lang.rewrite`]) to the Teal files given to `cosmic fix` that the build refused.
--- For example, a number in `..` becomes `tostring(n)`, and a `boolean?` condition becomes `x == true`. The rewrites
--- use the same path ([`Alone.edits`]) as cosmic agent's run on a refused snippet. They come from a pipeline built
--- over the working database that the refused build staged ([`Pipeline.build`]), so each module is checked with the
--- tree's modules it requires.
local type Driver = require("lang.driver")
local Pipeline = require("internal.build.pipeline")
local Alone = require("lang.alone")
local Rewrite = require("lang.rewrite")
local TreeProgram = require("lang.tree_program")
local Fs = require("cosmic.fs")
local Put = require("internal.build.fix.put")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")

local record FixRewrites
  --- The maximum number of rewrite rounds given to a file, the same as for a snippet ([`Rewrite.fixed`]).
  ROUNDS: integer
  --- The result of a run (or what it would make): a line for each rewrite
  --- (`a.tl:3:18: concat_type: `n` -> `tostring(n)``), the files written, reasons a file could not be read or
  --- written, and notes on why no rewrites were looked for. The build's own refusal, which the run already reported,
  --- says the rest.
  record Made
    told: {string}
    written: {string}
    failures: {string}
    notes: {string}
  end
end

FixRewrites.ROUNDS = 4

--- Applies rewrites to `files` (paths under `root`, as the build names them) in the tree at `root` with standing
--- `own`. If `checking` is true, it writes nothing and returns what it would make. Before writing a file, it lays out
--- the text with `lay`. If `lay` returns nil (refusing the text), the text is written as the rewrites left it.
function FixRewrites.make(root: string, own: boolean, files: {string}, checking: boolean,
                          lay: function(text: string, file: string): string?): FixRewrites.Made
  local told: mut {string} = {}
  local written: mut {string} = {}
  local failures: mut {string} = {}
  local notes: mut {string} = {}
  local made: FixRewrites.Made = { told = told, written = written, failures = failures, notes = notes }
  if #files == 0 then return made end
  local wanted: mut {string: boolean} = {}
  for _, file in ipairs(files) do
    wanted[file] = true
  end
  local options, options_trouble = Pipeline.options(root, own)
  if options == nil then
    notes[#notes + 1] = "no rewrites: " .. options_trouble
    return made
  end
  local db, open_trouble = Sqlite.open(build_paths.resolve(root).working)
  if db == nil then
    local why = "no rewrites: " .. tostring(open_trouble)
    notes[#notes + 1] = why
    return made
  end
  local built, built_trouble = Pipeline.build(db, options)
  local _, _ = db:close()
  if built == nil then
    notes[#notes + 1] = "no rewrites: " .. built_trouble
    return made
  end
  local build = built.build
  -- Lowers and checks `module` with `text` as the build checks a module, resolving its splice calls first
  -- ([`TreeProgram.splice`]), and returns the outcome. Returns nil and records the reason in a note if the module
  -- cannot be checked.
  local function checked(module: string, file: string, text: string, first: boolean): Driver.Outcome?
    if not first and build:replace(module, text) == nil then
      notes[#notes + 1] = "no rewrites of " .. file .. ": the build has no module " .. module
      return nil
    end
    local spliced, splice_trouble = TreeProgram.splice(build, module, file)
    if spliced == nil then
      notes[#notes + 1] = "no rewrites of " .. file .. ": " .. splice_trouble.text
    end
    build:lower({ module })
    return build:result(module, true)
  end
  for _, source in ipairs(built.index.sources) do
    local file = source.filename
    if wanted[file] == true and source.dialect == "tl" then
      local path = root .. "/" .. file
      local text, read_trouble = Fs.read(path)
      if text == nil then
        local why = tostring(read_trouble)
        failures[#failures + 1] = why
      elseif text ~= source.text then
        notes[#notes + 1] = "no rewrites of " .. file .. ": the build read another text of it"
      else
        -- Apply rewrites in rounds, as cosmic agent's run does ([`Rewrite.fixed`]).
        local applied = Rewrite.fixed(text, function(now: string): Driver.Outcome?
          return checked(source.module, file, now, now == text)
        end, function(result: Driver.Outcome?): {Rewrite.Edit}
          return if result ~= nil then Alone.edits(result) else {} end
        end, FixRewrites.ROUNDS)
        local why = ""
        if not checking and applied.text ~= text then
          why = Put.over(path, text, lay(applied.text, file) or applied.text)
          if why == "" then written[#written + 1] = file end
        end
        if why ~= "" then
          failures[#failures + 1] = why
        else
          for _, line in ipairs(Rewrite.told(file, applied.made)) do
            told[#told + 1] = line
          end
        end
      end
    end
  end
  return made
end

return FixRewrites
