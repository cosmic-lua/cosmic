--- A session of `cosmic repl`: Teal typed an entry at a time, where each entry is checked against all that came before
--- it and runs in the same scope.
---
--- The checker reads the whole session each time: the entries kept so far, then the new one, as one chunk. So a name has
--- the type it would have in a file, and a local typed in one entry is in scope in the next. What the generator writes
--- keeps the lines of the source, so the Lua of the new entry is the tail of the chunk's, and that tail alone runs.
---
--- A local at the top of an entry must outlive it, so its `local` is taken from the Lua, which makes the name a global of
--- the chunk; the chunk's globals are the session's cells ([`SCOPE`]), each a value under its name. As a local does, a
--- name declared again gets a new cell from there on, and a function written before goes on with the cell it was checked
--- with, whose type is the old one. So an entry runs in pieces, a scope for each declaration ([`pieces`]).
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
--- chunk's globals, read and write them. The `declared` names get new cells, and the others keep those of `old`. `all` are
--- the cells of each scope of the entry, which share a name that none declares. A module of the working directory runs at
--- its first `require`, in Lua alone, so it may wait where the program may.
local SCOPE <const> = [[
local cells, env, old, declared, all, globals, nearby, loaded = ...
for name, cell in pairs(old) do cells[name] = cell end
for _, name in ipairs(declared) do cells[name] = {} end
all[#all + 1] = cells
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
    if cell == nil then
      cell = {}
      for _, each in ipairs(all) do each[name] = each[name] or cell end
    end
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

--- A piece, loaded: what runs, and the names that take what it returns, in `env`.
local record Step
  chunk: Chunk
  names: {string}
  env: mut {string: any}
end

--- Fills `keys` and `fields` with those of `value`, a table: Teal types no table whose keys are of any type.
local FIELDS <const> = [[
local value, keys, fields = ...
for key, field in next, value do keys[#keys + 1], fields[#fields + 1] = key, field end
]]

--- `raised`, an error, as its text.
local function said(raised: any): string
  local ok, text = pcall(tostring, raised)
  return if ok then text else "an error that raises when it is shown" end
end

--- A part of an entry that runs in one scope.
local record Piece
  --- The names it declares, each in a new cell, before it runs, or after it where `gives`.
  names: {string}
  --- Whether its text returns the values of the names, which are read in the scope before.
  gives: boolean
  --- Its Lua, on the lines it has in the entry.
  text: string
end

--- The words that open what `end` or `until` closes. The `do` of a loop does.
local OPENS: {string: boolean} = { ["function"] = true, ["do"] = true, ["if"] = true, ["repeat"] = true }
--- What an expression goes on from into its next operand, and what stands before one. `@` is the compiler's own, for
--- metatables ([`internal.cosmic.compiled`]).
local BETWEEN: {string: boolean} = { ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["//"] = true, ["%"] = true,
  ["^"] = true, ["&"] = true, ["|"] = true, ["~"] = true, ["<<"] = true, [">>"] = true, [".."] = true, ["<"] = true,
  [">"] = true, ["<="] = true, [">="] = true, ["=="] = true, ["~="] = true, ["and"] = true, ["or"] = true, [","] = true,
  ["."] = true, [":"] = true, ["@"] = true }
local BEFORE: {string: boolean} = { ["not"] = true, ["-"] = true, ["#"] = true, ["~"] = true, ["@"] = true }
local BRACKETS: {string: boolean} = { ["("] = true, ["["] = true, ["{"] = true }

--- The token after what the opening token `at` begins: a bracket, or the `function` of a value.
local function past(tokens: Lexer.Tokens, at: integer): integer
  local depth = 0
  for i = at, Lexer.count(tokens) do
    if Lexer.kind(tokens, i) ~= "string" then
      local word = Lexer.text(tokens, i)
      if OPENS[word] == true or BRACKETS[word] == true then
        depth = depth + 1
      elseif word == "end" or word == "until" or word == ")" or word == "]" or word == "}" then
        depth = depth - 1
        if depth == 0 then return i + 1 end
      end
    end
  end
  return Lexer.count(tokens)
end

--- The token after the list of expressions, of Lua that is whole, which begins at token `at`.
local function after(tokens: Lexer.Tokens, at: integer): integer
  local i = at
  while true do
    -- An operand.
    while Lexer.kind(tokens, i) ~= "string" and BEFORE[Lexer.text(tokens, i)] == true do
      i = i + 1
    end
    local plain = Lexer.kind(tokens, i) ~= "string"
    i = if plain and (Lexer.text(tokens, i) == "function" or BRACKETS[Lexer.text(tokens, i)] == true) then past(tokens, i) else i + 1 end
    -- What it is called with and indexed by.
    while Lexer.kind(tokens, i) == "string" or BRACKETS[Lexer.text(tokens, i)] == true do
      i = if Lexer.kind(tokens, i) == "string" then i + 1 else past(tokens, i) end
    end
    if BETWEEN[Lexer.text(tokens, i)] ~= true then return i end
    i = i + 1
  end
end

--- The Lua of an entry in the pieces it runs in, or nil and why it cannot run.
local function pieces(lua: string): {Piece}?, string
  local out: mut {Piece} = {}
  local tokens = Lexer.lex(lua, "=repl").tokens
  local count = Lexer.count(tokens)
  --- The Lua from token `first` to before `last`, on its lines.
  local function text(first: integer, last: integer): string
    local from = Lexer.offset(tokens, first)
    local to = if last > count then #lua else Lexer.offset(tokens, last) - 1 end
    local _, lines = lua:sub(1, from - 1):gsub("\n", "")
    return ("\n"):rep(lines) .. lua:sub(from, to)
  end
  -- The names in scope from token `from` on, where the piece begins that is not written yet.
  local names: mut {string} = {}
  local from = 1
  local i = 1
  while i < count do
    local word = if Lexer.kind(tokens, i) ~= "string" then Lexer.text(tokens, i) else "" end
    if OPENS[word] == true or BRACKETS[word] == true then
      i = past(tokens, i)
    elseif word ~= "local" then
      i = i + 1
    else
      if from < i or #names > 0 then
        out[#out + 1] = { names = names, gives = false, text = text(from, i) }
      end
      names = {}
      if Lexer.text(tokens, i + 1) == "function" then
        names[1] = Lexer.text(tokens, i + 2)
        from = i + 1
        i = past(tokens, from)
      else
        local at = i
        repeat
          local name = Lexer.text(tokens, at + 1)
          names[#names + 1] = name
          at = at + 2
          if Lexer.text(tokens, at) == "<" then
            if Lexer.text(tokens, at + 1) == "close" then
              return nil, "a name of the session is never closed: write `do local " .. name ..
                " <close> = ... end`, with what uses it inside"
            end
            at = at + 3
          end
        until Lexer.text(tokens, at) ~= ","
        if Lexer.text(tokens, at) == "=" then
          local stop = after(tokens, at + 1)
          -- The word takes the place of the `=`, so that the values stay on their lines.
          out[#out + 1] = { names = names, gives = true, text = (text(at, stop):gsub("=", "return ", 1)) }
          names = {}
          at = stop
        end
        i = at
        from = at
      end
    end
  end
  if from < count or #names > 0 then
    out[#out + 1] = { names = names, gives = false, text = text(from, count) }
  end
  return out, ""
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
    local parts, trouble = pieces(tail)
    if parts == nil then return { outcome = "refused", text = trouble } end
    local first = assert(pieces(implied or ""))
    local nearby: mut {string: Chunk} = {}
    local globals = Globals.table()
    local scope = assert(load(SCOPE, "=repl_scope", "t", globals))
    local all: mut {{string: any}} = {}
    --- The globals of a scope over `old`, with the names `declared`, and its cells.
    local function scoped(old: {string: any}, declared: {string}, among: mut {{string: any}}): mut {string: any}, {string: any}
      local cells: mut {string: any} = {}
      local env: mut {string: any} = {}
      scope(cells, env, old, declared, among, globals, nearby, self.loaded)
      return env, cells
    end
    -- A module has no name of the session.
    local apart = scoped({}, {}, {})
    for name, near in pairs(made.nearby or {}) do
      local chunk, why = Compiled.load(near, "@" .. self.found[name]!.file, apart)
      if chunk == nil then return { outcome = "refused", text = tostring(why) } end
      nearby[name] = chunk
    end
    local env, cells = scoped(self.cells, {}, all)
    -- All is loaded before anything runs.
    local steps: mut {Step} = {}
    for _, list in ipairs({ first, parts }) do
      for _, piece in ipairs(list) do
        local outer = env
        if #piece.names > 0 then env, cells = scoped(cells, piece.names, all) end
        local chunk, why = Compiled.load(piece.text, "@repl", if piece.gives then outer else env end)
        if chunk == nil then return { outcome = "refused", text = tostring(why) } end
        steps[#steps + 1] = { chunk = chunk, names = if piece.gives then piece.names else {} end, env = env }
      end
    end
    local run = assert(load(RUN, "=repl_run", "t", globals))
    local ran: Ran = { ok = true, count = 0, values = {} }
    for _, step in ipairs(steps) do
      run(ran, step.chunk, function(raised: any): string
        return said(raised)
      end)
      if not ran.ok then return { outcome = "raised", text = said(ran.values[1]) } end
      for slot, name in ipairs(step.names) do
        step.env[name] = ran.values[slot]
      end
      if #step.names > 0 then ran = { ok = true, count = 0, values = {} } end
    end
    for _, piece in ipairs(first) do
      for _, name in ipairs(piece.names) do
        self.modules[name] = true
      end
    end
    for _, piece in ipairs(parts) do
      for _, name in ipairs(piece.names) do
        self.modules[name] = nil
      end
    end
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
