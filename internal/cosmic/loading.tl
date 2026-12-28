--- Loads a file of Teal into the program that runs, for [`cosmic.load`]: checks it alone ([`Alone.checked`]), as a module that
--- a line of Teal requires and gives the asked type, and runs what the checker wrote.
---
--- That the value has the type rests on this: the file is checked against the text that each module of the program was
--- built from ([`internal.cosmic.program_modules`]), and is given the module that the program runs. So a module of the
--- program is never read from the disk, and the modules of the program are all that it requires, for their types alone
--- too: a type of one may be made of the types of another. The one exception is a module that the program first
--- requires after it attached a database ([`Store.attach`] with `unchecked_bytecode`) that has another of that name.

local Alone = require("lang.alone")
local OwnRequire = require("internal.cosmic.own_require")
local Driver = require("lang.driver")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Lexer = require("lang.lexer")
local LibraryNames = require("internal.cosmic.library_names")
local ProgramModules = require("internal.cosmic.program_modules")
local source_run = require("internal.cosmic.source_run")
local Store = require("cosmic.store")

local record Loading
  --- A file to load, and the type that what it returns must have.
  record Asked
    path: string
    --- The directory that the names in its `require` calls start from.
    root: string
    --- The type, as the program writes it, and the Teal that binds the names it is written with.
    type: string
    names: string
  end

  --- What came of it: `value`, or why there is none.
  record Loaded
    why?: Failure
    value?: any
  end

  --- Checks and runs the file, or gives what it gave before where no file that it read has changed.
  load: function(asked: Asked): Loaded
end

--- The name that the loaded file goes by, which no file of a project has. A file that requires itself by it is a circle.
local LOADED <const> = "the loaded file"

--- A file as it was last loaded, to be given again.
local record Kept
  text: string
  --- The files that it was checked with.
  found: {string: Alone.Nearby}
  value: any
end

--- Each by its path, its root and the type asked for.
local kept: mut {string: Kept} = {}

--- What is told where the checker refuses the file and a module of the program that it read, one of `read`, has another
--- text on the disk by now, or "".
local function aged(read: {string: ProgramModules.Held}): string
  local script, main = source_run.script, source_run.main
  local own = if main ~= nil then Store.module_source(main) else nil end
  if script == nil or own == nil or script:sub(-#own.file) ~= own.file then return "" end
  local files: mut {string} = {}
  for _, source in pairs(read) do
    local now, _ = Fs.read(script:sub(1, #script - #own.file) .. source.file)
    -- The program holds the Teal that its build made of a template, and not the template.
    if now ~= source.text and source.file:match("%.tl$") ~= nil and not source.declared then
      files[#files + 1] = source.file
    end
  end
  if #files == 0 then return "" end
  table.sort(files)
  return "\nthe program still has the " .. table.concat(files, ", ") .. " it started with: start it again to use the changed text"
end

--- What `made` refuses the file for. Where nothing is wrong in a file, the one error left is that of the line that asks: the
--- file returns another type, which is told at its last `return`.
local function refusal(made: Alone.Made, asked: Loading.Asked, text: string): string
  local lines: mut {string} = {}
  local returned = ""
  local missing = false
  for _, line in ipairs(made.told) do
    local problem = line.problem
    if line.file ~= LOADED then
      lines[#lines + 1] = line.text
      if problem ~= nil and problem.code == "require_unknown" then missing = true end
    elseif problem ~= nil and problem.code == "not_assignable" then
      returned = problem.msg:gsub("^`require%b()` is ", "it returns "):gsub(" as the value of `value`", "")
    elseif returned == "" then
      returned = "it returns no value of a type that is written out"
    end
  end
  if missing then
    lines[#lines + 1] = "a loaded file finds the modules that the program requires, and the files below `" .. asked.root .. "`"
  end
  if #lines > 0 then return table.concat(lines, "\n") end
  local chunk = Driver.parse(Driver.source(LOADED, asked.path, text, "tl")).chunk
  local last = chunk.body.stats[#chunk.body.stats]
  local at = if last ~= nil and last.kind == "Return" then
    ":" .. tostring(Lexer.y(chunk.tokens, last.first)) .. ":" .. tostring(Lexer.x(chunk.tokens, last.first)) else "" end
  return asked.path .. at .. ": " .. returned .. ": the program loads it as `" .. asked.type .. "`"
end

--- What the file `path` raised as it ran, in `words`, as a failure that names the file.
local function raised_by(path: string, words: string): Failure
  return if words:find("^%S+%.%a+:%d+: ") ~= nil then Failure.new(words) else Failure.new("it raised: " .. words, path) end
end

function Loading.load(asked: Loading.Asked): Loading.Loaded
  local path, root = asked.path, asked.root
  local text, unread = Fs.read(path)
  if text == nil then return { why = unread } end
  -- The program may move to another directory between two loads.
  local whole, rootless = Fs.absolute(path)
  if whole == nil then return { why = rootless } end
  local below, homeless = Fs.absolute(root)
  if below == nil then return { why = homeless } end
  local key = table.concat({ whole, below, asked.names, asked.type }, "\0")
  local before = kept[key]
  if before ~= nil and before.text == text and not ProgramModules.moved(root, before.found) then
    return { value = before.value }
  end
  local modules = ProgramModules.held()
  for name in asked.names:gmatch("require%(\"([^\"]+)\"%)") do
    -- Its text and its state are of the file that was loaded, and the disk may have others by now.
    if modules[name] == nil and not LibraryNames.has(name) then
      return { why = Failure.new("a loaded file loads others only as types of modules that the program itself requires, and `" ..
          name .. "` is none: require it in the program", path) }
    end
  end
  local options, trouble = Alone.options()
  if options == nil then return { why = Failure.new(trouble, path) } end
  local read: mut {string: ProgramModules.Held} = {}
  local near: mut {string: Alone.Nearby} = {}
  local find = ProgramModules.provider(root, Alone.carried(), near, read)
  options.nearby = near
  options.lax = true
  options.standard = function(name: string): Driver.Source?
    if name ~= LOADED then return find(name) end
    near[name] = { file = path, text = text }
    return Driver.source(name, path, text, "tl")
  end
  local made = Alone.checked(LOADED, asked.names .. "local value: " .. asked.type .. " = require(\"" .. LOADED ..
      "\") return value\n", options)
  local code = made.code
  if code == nil then return { why = Failure.new(refusal(made, asked, text) .. aged(read)) } end
  local nearby: mut {string: OwnRequire.Near} = {}
  for name, lua in pairs(made.nearby or {}) do
    nearby[name] = { file = near[name]!.file, code = lua }
  end
  near[LOADED] = nil
  local none: {string: boolean} = {}
  local running = source_run.chunk
  local globals, unmade = OwnRequire.globals(none, nearby, nil, if running ~= nil then running.require else nil end)
  if globals == nil then return { why = Failure.new(unmade) } end
  local chunk, unloaded = OwnRequire.load(path, code, globals)
  if chunk == nil then return { why = Failure.new(unloaded) } end
  local ran, value = pcall(chunk)
  if not ran then return { why = raised_by(path, tostring(value)) } end
  -- A file that waits as it starts lets another task load it too: all are given what the first of them made.
  local first = kept[key]
  if first ~= nil and first ~= before then
    -- Where that one is of another text, this one may be the older: the next load sees by the file which it is.
    local same = first.text == text and not ProgramModules.moved(root, first.found)
    return { value = if same then first.value else value end }
  end
  kept[key] = { text = text, found = near, value = value }
  return { value = value }
end

return Loading
