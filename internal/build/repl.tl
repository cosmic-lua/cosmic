--- A session of `cosmic repl`: Teal typed an entry at a time, where each entry is checked against all that came before
--- it and runs in the same scope.
---
--- The checker reads the whole session each time: the entries kept so far, then the new one, as one chunk. So a name has
--- the type it would have in a file, and a local typed in one entry is in scope in the next. What the generator writes
--- keeps the lines of the source, so the Lua of the new entry is the tail of the chunk's, and that tail alone runs.
---
--- A local at the top of an entry must outlive it, so its `local` is taken from the Lua, which makes the name a global of
--- the chunk; the chunk's globals are the session's cells ([`SCOPE`]), each a value under its name. A name declared again
--- gets a new cell: a function of an earlier entry goes on with the cell it was checked with, whose type is the old one. An entry
--- has one cell for each name, so one that would need two, for the old and the new, is refused ([`doubled`]).
---
---     local session = Repl.new()
---     print(session:enter("local x = 20").text)         -- ""
---     print(session:enter("x + 1").text)                -- "21"

local type Driver = require("internal.build.driver")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Pipeline = require("internal.build.pipeline")
local Nearby = require("internal.build.chunk_requires")
local Compiled = require("internal.cosmic.compiled")
local Globals = require("internal.cosmic.globals")

local record Repl
  --- What came of an entry.
  enum Outcome
    --- It ran. `text` shows the values of an expression, "" where there are none.
    "ran"
    --- It is not whole: more lines are to come, and nothing ran.
    "more"
    --- The checker refused it, and nothing ran. `text` says why.
    "refused"
    --- It raised. `text` is the error; what it declared is not kept.
    "raised"
  end

  record Answer
    outcome: Outcome
    text: string
  end

  --- A new session, or nil and why where this tool holds no declarations.
  new: function(): Session?, string
end

--- A chunk, as it is loaded.
local type Chunk = function(...: any): any...

--- How the names of a chunk reach the session: fills `cells`, which holds a one-slot table for each name, and makes `env`, the
--- chunk's globals, read and write them. The `declared` names are given new cells, which start with what the name held
--- before, as `local x = x + 1` reads the old `x`. A module of the working directory runs at its first `require`, in Lua
--- alone, so it may wait where the program may.
local SCOPE <const> = [[
local cells, env, old, declared, globals, nearby, loaded = ...
for name, cell in pairs(old) do cells[name] = cell end
for name in pairs(declared) do cells[name] = { old[name] and old[name][1] } end
local function require(name)
  if loaded[name] ~= nil then return loaded[name] end
  if nearby[name] == nil then return globals.require(name) end
  local value = nearby[name](name)
  if value == nil then value = true end
  loaded[name] = value
  return value
end
setmetatable(env, {
  __index = function(_, name)
    local cell = cells[name]
    if cell ~= nil then return cell[1] end
    if name == "require" then return require end
    return globals[name]
  end,
  __newindex = function(_, name, value)
    local cell = cells[name]
    if cell == nil then cell = {} cells[name] = cell end
    cell[1] = value
  end,
})
]]

--- What came of a chunk that ran.
local record Ran
  --- Whether it returned.
  mut ok: boolean
  --- How many values it returned, some of which may be nil.
  mut count: integer
  --- They, or the error alone.
  mut values: {any}
end

--- Runs `chunk` with `xpcall` and says in `ran` what came of it.
local RUN <const> = [[
local ran, chunk, handler = ...
local function keep(ok, ...) ran.ok, ran.count, ran.values = ok, select("#", ...), { ... } end
keep(xpcall(chunk, handler))
]]

--- Fills `keys` and `fields` with those of `value`, a table: Teal types no table whose keys are of any type.
local FIELDS <const> = [[
local value, keys, fields = ...
for key, field in next, value do keys[#keys + 1], fields[#fields + 1] = key, field end
]]

--- Why the entry `text`, which the checker took, cannot run, or "": it declares a name twice, uses one that it declares
--- after, or closes one, which would be at the end of the entry. `held` are the names of the session so far.
local function doubled(text: string, held: {string: any}): string
  local chunk = Parser.parse(Lexer.lex(text, "=repl"), "=repl", "tl").chunk
  local tokens = chunk.tokens
  --- Whether `name` is used from token `first` to `last`, and with `inside` whether in a function there.
  local function used(name: string, first: integer, last: integer, inside: boolean): boolean
    local depth = 0
    for i = first, last do
      local word = Lexer.text(tokens, i)
      if Lexer.kind(tokens, i) ~= "string" then
        if word == "function" then depth = depth + 1 end
        local before = if i > 1 then Lexer.text(tokens, i - 1) else "" end
        if word == name and before ~= "." and before ~= ":" and (not inside or depth > 0) then
          return true
        end
      end
    end
    return false
  end
  local declared: mut {string: boolean} = {}
  for _, stat in ipairs(chunk.body.stats) do
    local names: mut {string} = {}
    if stat.kind == "LocalFunction" then
      names[1] = stat.name.name
    elseif stat.kind == "Local" then
      for _, binding in ipairs(stat.bindings) do
        names[#names + 1] = binding.name
      end
      for i = stat.first, stat.last do
        if Lexer.text(tokens, i) == "<" and Lexer.text(tokens, i + 1) == "close" and Lexer.text(tokens, i + 2) == ">" then
          return "a name of the session is never closed: write `do local " .. (names[1] or "x") .. " <close> = ... end`, with what uses it inside"
        end
      end
    end
    for _, name in ipairs(names) do
      if name == "_" then continue end
      if declared[name] == true then
        return "`" .. name .. "` is declared twice in one entry: write the second as an entry of its own"
      end
      if held[name] ~= nil and used(name, 1, stat.first - 1, false) then
        return "`" .. name .. "` is used before this entry declares it again: write the declaration as an entry of its own"
      end
      -- What it begins with may read the old one; a function there would read the new.
      if held[name] ~= nil and stat.kind == "Local" and used(name, stat.first, stat.last, true) then
        return "a function in the new `" .. name .. "` uses the old one: give the new one another name"
      end
      declared[name] = true
    end
  end
  return ""
end

--- `raised`, an error, as its text.
local function said(raised: any): string
  local ok, text = pcall(tostring, raised)
  return if ok then text else "an error that raises when it is shown" end
end

--- The Lua of an entry with the `local` of its own top level taken out, and the names it declares there.
local function opened(lua: string): string, {string: boolean}
  local names: mut {string: boolean} = {}
  local tokens = Lexer.lex(lua, "=repl").tokens
  local count = Lexer.count(tokens)
  local out: mut {string} = {}
  local from = 1
  local depth = 0
  local i = 1
  while i <= count do
    local word = Lexer.text(tokens, i)
    local plain = Lexer.kind(tokens, i) ~= "string"
    if plain and (word == "function" or word == "do" or word == "if" or word == "repeat") then
      depth = depth + 1
    elseif plain and (word == "end" or word == "until") then
      depth = depth - 1
    elseif plain and word == "local" and depth == 0 then
      out[#out + 1] = lua:sub(from, Lexer.offset(tokens, i) - 1)
      from = Lexer.offset(tokens, i) + Lexer.length(tokens, i)
      if Lexer.text(tokens, i + 1) == "function" then
        names[Lexer.text(tokens, i + 2)] = true
      else
        local at = i + 1
        while true do
          names[Lexer.text(tokens, at)] = true
          at = at + 1
          -- An attribute (`<const>`) is the checker's, which has judged it.
          if Lexer.text(tokens, at) == "<" then
            out[#out + 1] = lua:sub(from, Lexer.offset(tokens, at) - 1)
            from = Lexer.offset(tokens, at + 2) + Lexer.length(tokens, at + 2)
            at = at + 3
          end
          if Lexer.text(tokens, at) ~= "," then break end
          at = at + 1
        end
        if Lexer.text(tokens, at) ~= "=" then
          out[#out + 1] = lua:sub(from, Lexer.offset(tokens, at - 1) + Lexer.length(tokens, at - 1) - 1) .. " = nil"
          from = Lexer.offset(tokens, at - 1) + Lexer.length(tokens, at - 1)
        end
        i = at - 1
      end
    end
    i = i + 1
  end
  out[#out + 1] = lua:sub(from)
  return table.concat(out), names
end

--- The lines of `text` from line `first` on, and those before it.
local function split(text: string, first: integer): string, string
  local at = 1
  for _ = 2, first do
    local stop = text:find("\n", at, true)
    if stop == nil then return "", text end
    at = stop + 1
  end
  return text:sub(at), text:sub(1, at - 1)
end

local MOST_DEPTH <const> = 4
local MOST_ITEMS <const> = 50

--- A key of a table as its literal writes it.
local function key_shown(key: any): string
  if key is string then
    return if key:find("^[%a_][%w_]*$") ~= nil then key else "[" .. string.format("%q", key) .. "]" end
  end
  return "[" .. tostring(key) .. "]"
end

--- `parts`, the short items of a list put together into rows, so that a long list of numbers is no column of them.
local function rows(parts: {string}): mut {string}
  local out: mut {string} = {}
  local row = ""
  for _, part in ipairs(parts) do
    if row == "" then
      row = part
    elseif #row + #part < 90 and not (row .. part):find("[\n{]") then
      row = row .. ", " .. part
    else
      out[#out + 1] = row
      row = part
    end
  end
  if row ~= "" then out[#out + 1] = row end
  return out
end

--- `value` as a person reads it: a string in quotes, a table with its fields, sorted, each on a line of its own where they
--- are too wide for one. `within` holds the tables around it, so one that holds itself is not shown for ever.
local function shown(value: any, indent: string, within: {any}): string
  if value is string then return (string.format("%q", value):gsub("\\\n", "\\n")) end
  -- A value of a class that says how it reads, as a Failure does, is shown so.
  local own = tostring(value)
  if type(value) ~= "table" or own:find("^table: ") == nil then return own end
  if #within >= MOST_DEPTH then return "{ ... }" end
  local inside: mut {any} = { value }
  for _, outer in ipairs(within) do
    if outer == value then return "{ ... }" end
    inside[#inside + 1] = outer
  end
  local parts: mut {string} = {}
  local listed = 0
  while rawget(value, listed + 1) ~= nil do
    listed = listed + 1
    if listed <= MOST_ITEMS then
      local item = shown(rawget(value, listed), indent .. "  ", inside)
      parts[#parts + 1] = item
    end
  end
  local named: mut {{string}} = {}
  local keys: mut {any} = {}
  local fields: mut {any} = {}
  assert(load(FIELDS, "=repl_fields", "t"))(value, keys, fields)
  for slot, key in ipairs(keys) do
    if not (key is integer and key >= 1 and key <= listed) then
      local pair = { key_shown(key), if #named < MOST_ITEMS then shown(fields[slot], indent .. "  ", inside) else "" end }
      named[#named + 1] = pair
    end
  end
  table.sort(named, function(a: {string}, b: {string}): boolean return a[1]! < b[1]! end)
  for slot, pair in ipairs(named) do
    if slot > MOST_ITEMS then break end
    parts[#parts + 1] = pair[1]! .. " = " .. pair[2]!
  end
  local more = math.max(listed - MOST_ITEMS, 0) + math.max(#named - MOST_ITEMS, 0)
  if more > 0 then parts[#parts + 1] = "... " .. tostring(more) .. " more" end
  if #parts == 0 then return "{}" end
  if #named == 0 then parts = rows(parts) end
  local line = "{ " .. table.concat(parts, ", ") .. " }"
  if #line + #indent <= 100 and line:find("\n", 1, true) == nil then return line end
  return "{\n" .. indent .. "  " .. table.concat(parts, ",\n" .. indent .. "  ") .. ",\n" .. indent .. "}"
end

--- `values`, what an expression gave, as a person reads them.
function Repl.shown(values: {any}, count: integer): string
  local parts: mut {string} = {}
  for slot = 1, count do
    parts[slot] = shown(values[slot], "", {})
  end
  return table.concat(parts, ", ")
end

--- What the parser says of `text`: "whole", "more" where it ends too early, or "wrong".
local function reading(text: string): string
  local parsed = Parser.parse(Lexer.lex(text, "=repl"), "=repl", "tl")
  local first = parsed.errors[1]
  if first == nil then return "whole" end
  local tokens = parsed.chunk.tokens
  local ending = Lexer.offset(tokens, Lexer.count(tokens))
  -- A string or a comment of many lines that has not ended, or a token wanted where the text ends.
  if first.code == "unterminated_long_string" or first.code == "unterminated_long_comment" or first.offset >= ending then
    return "more"
  end
  return "wrong"
end

--- Whether the last statement of `text`, which parses, is a `return`.
local function returns(text: string): boolean
  local stats = Parser.parse(Lexer.lex(text, "=repl"), "=repl", "tl").chunk.body.stats
  local last = stats[#stats]
  return last ~= nil and last.kind == "Return"
end

--- `line`, a line of the checker's about the chunk, told as one about the entry: `before` lines stand above it, and its
--- first line has `lead` bytes the person did not type.
local function placed(line: string, before: integer, lead: integer): string
  local out = line:gsub("^repl:(%d+):(%d+): ", function(row: string, column: string): string
    local y = (assert(math.tointeger(tonumber(row)))) - before
    local x = (assert(math.tointeger(tonumber(column)))) - (if y == 1 then lead else 0 end)
    return if y < 1 then "" else tostring(y) .. ":" .. tostring(x) .. ": " end
  end)
  -- The other place some of them name.
  out = out:gsub("on line (%d+)", function(row: string): string
    local y = (assert(math.tointeger(tonumber(row)))) - before
    return if y < 1 then "in an earlier entry" else "on line " .. tostring(y) end
  end)
  out = out:gsub("declared at (%d+):(%d+)", function(row: string, column: string): string
    local y = (assert(math.tointeger(tonumber(row)))) - before
    return if y < 1 then "declared in an earlier entry" else "declared at " .. tostring(y) .. ":" .. column end
  end)
  return out
end

--- One session: what its entries declared, and the values.
local class Session
  --- The entries kept so far, each ending in a newline, under a first line left empty, on which the checker writes the
  --- `require` of a module named but not required ([`Pipeline.implied`]).
  mut text: string
  --- Its lines.
  mut lines: integer
  --- The cell of each name ([`SCOPE`]).
  mut cells: {string: any}
  checker: Pipeline.Kept
  --- The modules of the working directory the checker read, and those that ran.
  found: mut {string: Pipeline.Nearby}
  loaded: mut {string: any}
  --- The names it has only from a module that an entry named and nothing required.
  modules: mut {string: boolean}

  --- Checks and runs `entry`: an expression, whose values it shows, or statements.
  function enter(self, entry: string): Repl.Answer
    if entry:find("%S") == nil then return { outcome = "ran", text = "" } end
    -- An expression is read as what it returns. A call is one too.
    local lead = "return "
    local expression = reading(lead .. entry)
    if expression ~= "whole" then
      local statements = reading(entry)
      if expression == "more" or statements == "more" then
        return { outcome = "more", text = "" }
      end
      if statements == "whole" and returns(entry) then
        return { outcome = "refused", text = "an entry has nothing to return to: type the expression alone" }
      end
      lead = ""
    end
    local trouble = doubled(entry, self.cells)
    if trouble ~= "" and lead == "" then return { outcome = "refused", text = trouble } end
    local made = self.checker:check(self.text .. lead .. entry .. "\n")
    local code = made.code
    if code == nil then
      local lines: mut {string} = {}
      for _, line in ipairs(made.lines) do
        lines[#lines + 1] = placed(line, self.lines, #lead)
      end
      return { outcome = "refused", text = table.concat(lines, "\n") }
    end
    local tail, before = split(code, self.lines + 1)
    -- The modules the entry named and nothing requires: from now on the session requires them.
    local implied = before:match("^[^\n]*")
    if implied ~= nil and implied:find("%S") == nil then implied = "" end
    local required, modules = opened(implied or "")
    local body, named = opened(tail)
    local declared: mut {string: boolean} = {}
    local lua = required .. " " .. body
    for name in pairs(modules) do
      self.modules[name] = true
      declared[name] = true
    end
    for name in pairs(named) do
      self.modules[name] = nil
      declared[name] = true
    end
    local nearby: mut {string: Chunk} = {}
    local globals = Globals.table()
    local cells: mut {string: any} = {}
    local env: mut {string: any} = {}
    local scope = assert(load(SCOPE, "=repl_scope", "t", globals))
    scope(cells, env, self.cells, declared, globals, nearby, self.loaded)
    for name, near in pairs(made.nearby or {}) do
      local chunk, why = Compiled.load(near, "@" .. self.found[name]!.file, env)
      if chunk == nil then return { outcome = "refused", text = tostring(why) } end
      nearby[name] = chunk
    end
    local chunk, why = Compiled.load(lua, "@repl", env)
    if chunk == nil then return { outcome = "refused", text = tostring(why) } end
    local run = assert(load(RUN, "=repl_run", "t", globals))
    local ran: Ran = { ok = false, count = 0, values = {} }
    run(ran, chunk, function(raised: any): string
      return said(raised)
    end)
    if not ran.ok then return { outcome = "raised", text = said(ran.values[1]) } end
    self.cells = cells
    if lead == "" then
      self.text = self.text .. (implied or "") .. " " .. entry .. "\n"
    elseif implied ~= "" then
      self.text = self.text .. (implied or "") .. "\n"
    end
    local _, lines = self.text:gsub("\n", "")
    self.lines = lines
    -- A class may raise as it says how it reads.
    local ok, text = pcall(Repl.shown, ran.values, ran.count)
    return if ok then { outcome = "ran", text = text } else { outcome = "raised", text = said(text) } end
  end

  --- The names the session declared, sorted.
  function names(self): {string}
    local names: mut {string} = {}
    for name in pairs(self.cells) do
      if self.modules[name] == nil then names[#names + 1] = name end
    end
    table.sort(names)
    return names
  end
end

--- A new session, or nil and why where this tool holds no declarations.
function Repl.new(): Session?, string
  local options, trouble = Pipeline.alone()
  if options == nil then return nil, trouble end
  local found: mut {string: Pipeline.Nearby} = {}
  local carried = Pipeline.carried()
  local near = Nearby.provider({ "." }, found)
  options = { globals = options.globals, types = options.types, project = options.project, nearby = found, lax = true,
    throwaway = true, goes_on = true,
    standard = function(module: string): Driver.Source?
      return carried(module) or near(module)
    end }
  local cells: {string: any} = {}
  local loaded: mut {string: any} = {}
  local modules: mut {string: boolean} = {}
  local session: Session = { modules = modules, text = "\n", lines = 1, cells = cells, found = found, loaded = loaded,
    checker = Pipeline.kept_alone("repl", options, nil, false, false) }
  return session, ""
end

return Repl
