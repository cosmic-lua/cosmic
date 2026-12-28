--- Loads a file of Teal into the program that `cosmic` runs, for [`cosmic.load`]: checks it alone ([`Pipeline.checked_alone`]), as a
--- module that a line of Teal requires and gives the asked type, and runs what the checker wrote.
---
--- That the value has the type rests on this: the file is checked against the text that each module of the program was
--- built from, and is given the module that the program runs. So a module of the program is never read from the disk, and
--- the modules of the program are all that its main file requires, for their types alone too: a type of one may be made
--- of the types of another.

local Driver = require("internal.build.driver")
local Fs = require("cosmic.fs")
local Lexer = require("lang.lexer")
local type Loading = require("internal.cosmic.loading")
local Nearby = require("internal.build.chunk_requires")
local Pipeline = require("internal.build.pipeline")
local source_run = require("internal.cosmic.source_run")
local standalone = require("internal.build.standalone")
local Store = require("cosmic.store")

local record FileLoading
  --- What [`Loading.load`] is, in a program that this binary runs from its source.
  load: function(asked: Loading.Asked): Loading.Loaded
end

--- The name that the loaded file goes by.
local LOADED <const> = "loaded_file"

--- A file as it was last loaded, to be given again.
local record Kept
  text: string
  --- The files that it was checked with.
  found: {string: Pipeline.Nearby}
  value: any
end

--- Each by its path, its root and the type asked for.
local kept: mut {string: Kept} = {}

--- The modules of the program that runs, each with its file and its text, once they were asked for.
local record Program
  mut modules?: {string: Store.Source}
end
local program: Program = {}

--- The modules that the main file of the program requires, directly or through another, less the main file, which runs once.
local function held(): {string: Store.Source}
  local before = program.modules
  if before ~= nil then return before end
  local out: mut {string: Store.Source} = {}
  local main = source_run.main
  -- A file that ran alone requires only the library.
  local project = if source_run.projection ~= nil then Store.databases()[1] else nil end
  if main ~= nil and project ~= nil then
    local rows, why = project:rows("WITH RECURSIVE reached(path) AS (SELECT ?1 UNION SELECT i.requires FROM imports i " ..
        "JOIN reached r ON i.path = r.path) SELECT path FROM reached", { { text = main } })
    if rows == nil then error("load: reading the modules of the program: " .. tostring(why), 0) end
    for _, row in ipairs(rows) do
      local name = row:text(1)
      local source = if name ~= main and name:sub(1, 7) ~= "cosmic." then Store.module_source(name) else nil end
      if source ~= nil then out[name] = source end
    end
  end
  program.modules = out
  return out
end

--- What is told where the checker refuses the file and a module of the program that it read, one of `read`, has another
--- text on the disk by now, or "".
local function aged(read: {string: Store.Source}): string
  local script, main = source_run.script, source_run.main
  local own = if main ~= nil then Store.module_source(main) else nil end
  if script == nil or own == nil or script:sub(-#own.file) ~= own.file then return "" end
  local files: mut {string} = {}
  for _, source in pairs(read) do
    local now, _ = Fs.read(script:sub(1, #script - #own.file) .. source.file)
    -- The program holds the Teal that its build made of a template, and not the template.
    if now ~= source.text and source.file:match("%.tl$") ~= nil then
      files[#files + 1] = source.file
    end
  end
  if #files == 0 then return "" end
  table.sort(files)
  return "\nthe program still has the " .. table.concat(files, ", ") .. " it started with: start it again to use the changed text"
end

--- What `made` refuses the file for. Where nothing is wrong in a file, the one error left is that of the line that asks: the
--- file returns another type, which is told at its last `return`.
local function refusal(made: Pipeline.Alone, asked: Loading.Asked, text: string): string
  local lines: mut {string} = {}
  local returned = ""
  for _, line in ipairs(made.told) do
    local problem = line.problem
    if line.file ~= LOADED then
      lines[#lines + 1] = line.text
    elseif problem ~= nil and problem.code == "not_assignable" then
      returned = problem.msg:gsub("^`require%b()` is ", "it returns "):gsub(" as the value of `value`", "")
    elseif returned == "" then
      returned = "it returns no value of a type that is written out"
    end
  end
  if #lines > 0 then return table.concat(lines, "\n") end
  local chunk = Driver.parse(Driver.source(LOADED, asked.path, text, "tl")).chunk
  local last = chunk.body.stats[#chunk.body.stats]
  local at = if last ~= nil and last.kind == "Return" then
    ":" .. tostring(Lexer.y(chunk.tokens, last.first)) .. ":" .. tostring(Lexer.x(chunk.tokens, last.first)) else "" end
  return asked.path .. at .. ": " .. returned .. ": the program loads it as `" .. asked.type .. "`"
end

function FileLoading.load(asked: Loading.Asked): Loading.Loaded
  local path, root = asked.path, asked.root
  local text, unread = Fs.read(path)
  if text == nil then return { why = tostring(unread) } end
  local key = table.concat({ path, root, asked.names, asked.type }, "\0")
  local before = kept[key]
  if before ~= nil and before.text == text and not Nearby.moved({ root }, before.found) then
    return { why = "", value = before.value }
  end
  local options, trouble = Pipeline.alone()
  if options == nil then return { why = path .. ": " .. trouble } end
  local modules = held()
  local read: mut {string: Store.Source} = {}
  local near: mut {string: Pipeline.Nearby} = {}
  local below = Nearby.provider({ root }, near)
  local carried = Pipeline.carried()
  options.nearby = near
  options.lax = true
  options.standard = function(name: string): Driver.Source?
    local mine = modules[name]
    if name == LOADED then
      near[name] = { file = path, text = text }
      return Driver.source(name, path, text, "tl")
    elseif mine ~= nil then
      read[name] = mine
      return Driver.source(name, mine.file, mine.text, "tl")
    elseif name == source_run.main then
      return nil
    end
    return carried(name) or below(name)
  end
  local made = Pipeline.checked_alone(LOADED, asked.names .. "local value: " .. asked.type .. " = require(\"" .. LOADED ..
      "\") return value\n", options)
  local code = made.code
  if code == nil then return { why = refusal(made, asked, text) .. aged(read) } end
  local nearby: mut {string: standalone.Near} = {}
  for name, lua in pairs(made.nearby or {}) do
    nearby[name] = { file = near[name]!.file, code = lua }
  end
  near[LOADED] = nil
  local none: {string: boolean} = {}
  local chunk, unloaded = standalone.loaded_with(path, code, none, nearby)
  if chunk == nil then return { why = unloaded } end
  local ran, value = pcall(chunk)
  if not ran then return { why = tostring(value) } end
  kept[key] = { text = text, found = near, value = value }
  return { why = "", value = value }
end

return FileLoading
