--- A `cosmic repl` session: Teal typed one entry at a time. Each entry is checked against all earlier entries and
--- runs in the same scope.
---
--- The checker reads the whole session as one chunk each time: the kept entries followed by the new entry. A name
--- therefore has the type it would have in a file, and a local declared in one entry stays in scope in the next. The
--- generator preserves the source lines, so the Lua for the new entry is the tail of the chunk, and only that tail
--- runs.
---
--- A top-level local must outlive its entry, so its `local` keyword is removed from the Lua, making the name a global
--- of the chunk. The chunk's globals are the session's cells ([`SCOPE`]), each holding a value under its name. Like a
--- local, a redeclared name gets a new cell from that point on, and an earlier function keeps the cell it was checked
--- with, with the old type. An entry therefore runs in pieces, with a scope for each declaration ([`pieces`]).
---
---     local session = Repl.new()
---     print(session:enter("local x = 20").text)         -- ""
---     print(session:enter("x + 1").text)                -- "21"

local type Driver = require("lang.driver")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Alone = require("lang.alone")
local Nearby = require("lang.chunk_requires")
local Compiled = require("internal.cosmic.compiled")
local Globals = require("internal.cosmic.globals")

local record Repl
  --- The result of an entry.
  enum Outcome
    --- The entry ran. `text` shows the values of an expression, or "" if there are no values.
    "ran"
    --- The entry is incomplete: more lines are needed, and nothing ran.
    "more"
    --- The checker refused the entry, and nothing ran. `text` gives the reason.
    "refused"
    --- The entry raised an error. `text` is the error, and its declarations are not kept.
    "raised"
  end

  record Answer
    outcome: Outcome
    text: string
  end

  --- Returns a new session, or nil and an error message if this tool holds no declarations.
  new: function(): Session?, string
end

--- A loaded Lua chunk.
local type Chunk = function(...: any): any...

--- Connects a chunk's names to the session. Fills `cells` with a one-slot table for each name, and sets up `env` (the
--- chunk's globals) to read and write those cells. Names in `declared` get new cells, and other names keep their
--- cells from `old`. `all` lists the cell tables for every scope in the entry, which share any name that none of them
--- declares. A module in the working directory runs on its first `require`, in Lua alone, so it may wait wherever the
--- program may.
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

--- The result of running a chunk.
local record Ran
  --- True if the chunk returned.
  mut ok: boolean
  --- The number of values returned, some of which may be nil.
  mut count: integer
  --- The returned values, or the error alone.
  mut values: {any}
end

--- Runs `chunk` with `xpcall` and records the result in `ran`.
local RUN <const> = [[
local ran, chunk, handler = ...
local function keep(ok, ...) ran.ok, ran.count, ran.values = ok, select("#", ...), { ... } end
keep(xpcall(chunk, handler))
]]

--- A loaded piece: the chunk to run, the names that receive its return values, and `env`.
local record Step
  chunk: Chunk
  names: {string}
  env: mut {string: any}
end

--- Fills `keys` and `fields` with the keys and values of table `value`, because Teal has no table type with keys of
--- any type.
local FIELDS <const> = [[
local value, keys, fields = ...
for key, field in next, value do keys[#keys + 1], fields[#fields + 1] = key, field end
]]

--- Returns the error `raised` as text.
local function said(raised: any): string
  local ok, text = pcall(tostring, raised)
  return if ok then text else "an error that raises when it is shown" end
end

--- A part of an entry that runs in one scope.
local record Piece
  --- The names the piece declares, each in a new cell, created before the piece runs or after it if `gives` is true.
  names: {string}
  --- True if the piece's text returns the values of the declared names, evaluated in the previous scope.
  gives: boolean
  --- The piece's Lua code, on its original lines from the entry.
  text: string
end

--- Keywords that open a block closed by `end` or `until`. Loops are covered by `do`.
local OPENS: {string: boolean} = { ["function"] = true, ["do"] = true, ["if"] = true, ["repeat"] = true }
--- Operators that continue an expression into the next operand, and prefix operators that stand before an operand.
--- `@` is the compiler's own operator for metatables ([`internal.cosmic.compiled`]).
local BETWEEN: {string: boolean} = { ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["//"] = true, ["%"] = true,
  ["^"] = true, ["&"] = true, ["|"] = true, ["~"] = true, ["<<"] = true, [">>"] = true, [".."] = true, ["<"] = true,
  [">"] = true, ["<="] = true, [">="] = true, ["=="] = true, ["~="] = true, ["and"] = true, ["or"] = true, [","] = true,
  ["."] = true, [":"] = true, ["@"] = true }
local BEFORE: {string: boolean} = { ["not"] = true, ["-"] = true, ["#"] = true, ["~"] = true, ["@"] = true }
local BRACKETS: {string: boolean} = { ["("] = true, ["["] = true, ["{"] = true }

--- Returns the token index after the construct opened at `at` (a bracket or a `function` value).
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

--- Returns the token index after the complete Lua expression list beginning at token `at`.
local function after(tokens: Lexer.Tokens, at: integer): integer
  local i = at
  while true do
    -- An operand.
    while Lexer.kind(tokens, i) ~= "string" and BEFORE[Lexer.text(tokens, i)] == true do
      i = i + 1
    end
    local plain = Lexer.kind(tokens, i) ~= "string"
    i = if plain and (Lexer.text(tokens, i) == "function" or BRACKETS[Lexer.text(tokens, i)] == true) then past(tokens, i) else i + 1 end
    -- Call arguments and indexing.
    while Lexer.kind(tokens, i) == "string" or BRACKETS[Lexer.text(tokens, i)] == true do
      i = if Lexer.kind(tokens, i) == "string" then i + 1 else past(tokens, i) end
    end
    if BETWEEN[Lexer.text(tokens, i)] ~= true then return i end
    i = i + 1
  end
end

--- Splits an entry's Lua into the pieces it runs in. Returns nil and an error message if the entry cannot run.
local function pieces(lua: string): {Piece}?, string
  local out: mut {Piece} = {}
  local tokens = Lexer.lex(lua, "=repl").tokens
  local count = Lexer.count(tokens)
  --- Returns the Lua from token `first` up to `last` (exclusive), on its original lines.
  local function text(first: integer, last: integer): string
    local from = Lexer.offset(tokens, first)
    local to = if last > count then #lua else Lexer.offset(tokens, last) - 1 end
    local _, lines = lua:sub(1, from - 1):gsub("\n", "")
    return ("\n"):rep(lines) .. lua:sub(from, to)
  end
  -- Names in scope from token `from`, where the current unwritten piece begins.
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
          -- Replaces `=` with "return " so the values stay on their original lines.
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

--- Returns the lines of `text` from line `first` onward, followed by the lines before `first`.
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

--- Returns a table key formatted as a Lua table literal key.
local function key_shown(key: any): string
  if key is string then
    return if key:find("^[%a_][%w_]*$") ~= nil then key else "[" .. string.format("%q", key) .. "]" end
  end
  return "[" .. tostring(key) .. "]"
end

--- Packs short list items from `parts` into rows so a long list of numbers is not printed as a single column.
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

--- Formats `value` for display: strings in quotes, and tables with sorted fields on separate lines if they do not fit
--- on one line. `within` holds the enclosing tables so a self-referential table does not recurse forever.
local function shown(value: any, indent: string, within: {any}): string
  if value is string then return (string.format("%q", value):gsub("\\\n", "\\n")) end
  -- Use a class's own string representation when it defines one, such as Failure.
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

--- Formats the `count` expression results in `values` for display.
function Repl.shown(values: {any}, count: integer): string
  local parts: mut {string} = {}
  for slot = 1, count do
    parts[slot] = shown(values[slot], "", {})
  end
  return table.concat(parts, ", ")
end

--- Parses `text` and returns "whole", "more" if it ends early, or "wrong".
local function reading(text: string): string
  local parsed = Parser.parse(Lexer.lex(text, "=repl"), "=repl", "tl")
  local first = parsed.errors[1]
  if first == nil then return "whole" end
  local tokens = parsed.chunk.tokens
  local ending = Lexer.offset(tokens, Lexer.count(tokens))
  -- An unterminated long string or comment, or a token expected at the end of the text.
  if first.code == "unterminated_long_string" or first.code == "unterminated_long_comment" or first.offset >= ending then
    return "more"
  end
  return "wrong"
end

--- Returns true if the last statement of valid Teal `text` is a `return`.
local function returns(text: string): boolean
  local stats = Parser.parse(Lexer.lex(text, "=repl"), "=repl", "tl").chunk.body.stats
  local last = stats[#stats]
  return last ~= nil and last.kind == "Return"
end

--- Rewrites a checker diagnostic `line` from chunk coordinates to entry coordinates. The entry has `before` lines
--- above it and `lead` prepended bytes on its first line.
local function placed(line: string, before: integer, lead: integer): string
  local out = line:gsub("^repl:(%d+):(%d+): ", function(row: string, column: string): string
    local y = (assert(math.tointeger(tonumber(row)))) - before
    local x = (assert(math.tointeger(tonumber(column)))) - (if y == 1 then lead else 0 end)
    return if y < 1 then "" else tostring(y) .. ":" .. tostring(x) .. ": " end
  end)
  -- Rewrite secondary locations referenced in diagnostic messages.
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

--- A REPL session holding its declared entries and their values.
local class Session
  --- The kept entries, each ending in a newline, below an empty first line where the checker writes `require` calls
  --- for modules named without being required ([`Alone.implied`]).
  mut text: string
  --- Its lines.
  mut lines: integer
  --- The cell of each name ([`SCOPE`]).
  mut cells: {string: any}
  checker: Alone.Kept
  --- Working-directory modules read by the checker, and those that have run.
  found: mut {string: Alone.Nearby}
  loaded: mut {string: any}
  --- Names present only because an entry referenced a module without requiring it.
  modules: mut {string: boolean}

  --- Checks and runs `entry` as an expression (showing its values) or as statements.
  function enter(self, entry: string): Repl.Answer
    if entry:find("%S") == nil then return { outcome = "ran", text = "" } end
    -- Expressions, including calls, are parsed by prepending "return ".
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
    -- Modules referenced by the entry without a require: the session requires them from now on.
    local implied = before:match("^[^\n]*")
    if implied ~= nil and implied:find("%S") == nil then implied = "" end
    local parts, trouble = pieces(tail)
    if parts == nil then return { outcome = "refused", text = trouble } end
    local first = assert(pieces(implied or ""))
    local nearby: mut {string: Chunk} = {}
    local globals = Globals.table()
    local scope = assert(load(SCOPE, "=repl_scope", "t", globals))
    local all: mut {{string: any}} = {}
    --- Returns the globals table and cell table for a new scope over `old` with `declared` names.
    local function scoped(old: {string: any}, declared: {string}, among: mut {{string: any}}): mut {string: any}, {string: any}
      local cells: mut {string: any} = {}
      local env: mut {string: any} = {}
      scope(cells, env, old, declared, among, globals, nearby, self.loaded)
      return env, cells
    end
    -- Modules do not see session names.
    local apart = scoped({}, {}, {})
    for name, near in pairs(made.nearby or {}) do
      local chunk, why = Compiled.load(near, "@" .. self.found[name]!.file, apart)
      if chunk == nil then return { outcome = "refused", text = tostring(why) } end
      nearby[name] = chunk
    end
    local env, cells = scoped(self.cells, {}, all)
    -- Load all pieces before running any of them.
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
    -- Formatting a class value can raise an error.
    local ok, text = pcall(Repl.shown, ran.values, ran.count)
    return if ok then { outcome = "ran", text = text } else { outcome = "raised", text = said(text) } end
  end

  --- Returns the sorted names declared in the session.
  function names(self): {string}
    local names: mut {string} = {}
    for name in pairs(self.cells) do
      if self.modules[name] == nil then names[#names + 1] = name end
    end
    table.sort(names)
    return names
  end
end

--- Returns a new session, or nil and an error message if this tool holds no declarations.
function Repl.new(): Session?, string
  local options, trouble = Alone.options()
  if options == nil then return nil, trouble end
  local found: mut {string: Alone.Nearby} = {}
  local carried = Alone.carried()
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
    checker = Alone.keeping("repl", options, nil, false, false) }
  return session, ""
end

return Repl
