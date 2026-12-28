--- The modules that a file of Teal finds which is checked while the program runs ([`cosmic.load`], [`cosmic.teal`]): those of
--- the standard library, those of the program with the text it was built from, and the files below a directory.

local type Alone = require("lang.alone")
local Driver = require("lang.driver")
local LibraryNames = require("internal.cosmic.library_names")
local Nearby = require("lang.chunk_requires")
local source_run = require("internal.cosmic.source_run")
local type Sqlite = require("cosmic.sqlite")
local symbols = require("internal.cosmic.symbols")
local Store = require("cosmic.store")

local record ProgramModules
  --- A module of the program that runs.
  record Held
    file: string
    --- Its text, nil in a test whose store holds it without.
    text?: string
    --- Whether it is a declaration.
    declared: boolean
    --- Whether the program was built without it, as one that it asks for by `pcall(require, ...)`.
    absent?: boolean
  end

  --- The module that the program begins with, which runs once and which no file requires: that of `cosmic main.tl`, of a test
  --- or of a program that `cosmic build` wrote; nil for a chunk of `cosmic -e` and for the tool.
  main: function(): string?

  --- The modules that [`ProgramModules.main`] requires, directly or through another, or those of the chunk, by name. Read
  --- once.
  held: function(): {string: Held}

  --- Gives the modules that the checked file requires, each by its name. Those of the program that it gave are put in `read`,
  --- and those it read below `root` in `near`. It raises where a module of the program is held without its text. `carried` is the standard library's provider ([`Alone.carried`]).
  provider: function(root: string, carried: Driver.Provider, near: mut {string: Alone.Nearby}, read: mut {string: Held}): Driver.Provider

  --- Whether a file of `near`, read below `root`, has another text now, or is gone.
  moved: function(root: string, near: {string: Alone.Nearby}): boolean
end

local record State
  mut held?: {string: ProgramModules.Held}
end
local state: State = {}

function ProgramModules.main(): string?
  local run = source_run.main or source_run.test
  if run ~= nil or source_run.chunk ~= nil then return run end
  local databases = Store.databases()
  local own = databases[#databases]
  return if own ~= nil then symbols.program_main(own) else nil end
end

--- The modules of a program that begins with `main`, from the database it runs from. What a program attaches stands before that one,
--- and the binary's own is the last: it is the built program's, and to a source run or a test the tool's, which may hold
--- an older copy of the same modules. The walk stops at the library.
local function modules_of(main: string): mut {string: ProgramModules.Held}
  local out: mut {string: ProgramModules.Held} = {}
  local holding: Sqlite.Handle? = nil
  local databases = Store.databases()
  for index, each in ipairs(databases) do
    if index == #databases and holding ~= nil and (source_run.main ~= nil or source_run.test ~= nil) then
      break
    end
    local found, _ = each:rows("SELECT 1 FROM main.modules WHERE path = ?1", { { text = main } })
    if found ~= nil and #found > 0 then
      holding = each
    end
  end
  local database = holding
  if database == nil then return out end
  local rows, why = database:rows("WITH RECURSIVE reached(path) AS (SELECT ?1 UNION SELECT i.requires FROM " ..
      "(SELECT path, requires FROM imports UNION SELECT path, requires FROM decl_imports) i " ..
      "JOIN reached r ON i.path = r.path WHERE NOT " .. LibraryNames.where("i.requires") .. ") " ..
      "SELECT r.path, inflate(d.source), ifnull(m.file, m.path), iif(length(m.source) > 0, inflate(m.source), NULL) FROM reached r " ..
      "LEFT JOIN decls d ON d.path = r.path LEFT JOIN modules m ON m.path = r.path", { { text = main } })
  if rows == nil then error("reading the modules of the program: " .. tostring(why), 0) end
  for _, row in ipairs(rows) do
    local name = row:text(1)
    if name == main then continue end
    if not row:null(2) then
      out[name] = { file = name:gsub("%.", "/") .. ".d.tl", text = row:bytes(2), declared = true }
      continue
    end
    -- One that is absent or without its text is kept, so that no file of its name is taken for it.
    local absent = row:null(3)
    out[name] = { file = if absent then name else row:text(3) end, text = if row:null(4) then nil else row:bytes(4) end,
      declared = false, absent = absent }
  end
  return out
end

function ProgramModules.held(): {string: ProgramModules.Held}
  local before = state.held
  if before ~= nil then return before end
  local out: mut {string: ProgramModules.Held} = {}
  local chunk, main = source_run.chunk, ProgramModules.main()
  if chunk ~= nil then
    for name, module in pairs(chunk.modules) do
      out[name] = { file = module.file, text = module.text, declared = module.declared, absent = module.absent }
    end
  elseif main ~= nil then
    out = modules_of(main)
  end
  state.held = out
  return out
end

--- The file of module `name` below `root`: none for a name of the library's, and any other is the file's own, also where
--- the binary has a module of that name, as the tool and a program that checks Teal have the checker's.
local function below(root: string, name: string): Alone.Nearby?
  if name == "cosmic" or LibraryNames.has(name) then return nil end
  return Nearby.file({ root }, name)
end

function ProgramModules.provider(root: string, carried: Driver.Provider, near: mut {string: Alone.Nearby},
                                 read: mut {string: ProgramModules.Held}): Driver.Provider
  local modules, main = ProgramModules.held(), ProgramModules.main()
  return function(name: string): Driver.Source?
    local mine = modules[name]
    if mine ~= nil then
      if mine.absent == true then return nil end
      local text = mine.text
      if text == nil then
        error("the text of '" .. name .. "' is withheld: a test that checks or loads a file that requires it declares " ..
            "`Test.policy { store_text = true }`", 0)
      end
      read[name] = mine
      if mine.declared then return Driver.declarations(name, mine.file, text, {}) end
      return Driver.source(name, mine.file, text, "tl")
    elseif name == main then
      return nil
    end
    local library = carried(name)
    if library ~= nil then return library end
    local file = below(root, name)
    if file == nil then return nil end
    near[name] = file
    return Driver.source(name, file.file, file.text, "tl")
  end
end

function ProgramModules.moved(root: string, near: {string: Alone.Nearby}): boolean
  for name, file in pairs(near) do
    local now = below(root, name)
    if now == nil or now.file ~= file.file or now.text ~= file.text then return true end
  end
  return false
end

return ProgramModules
