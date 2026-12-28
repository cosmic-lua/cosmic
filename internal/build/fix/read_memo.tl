--- Caches what `cosmic fix` reads from each Teal file it lays out ([`internal.build.fix.read`]), keyed by the file's
--- path and text. A run over a tree whose files have not changed does not parse any of them again. Each entry holds
--- what the file's links read ([`SyntaxLinks.Settled`]), the functions that notes compare (`candidates`, for a file
--- they compare), and what the tree checks read from the file. A row holds all three, encoded as
--- [`internal.build.check_memo`] encodes rows. A row that does not decode is a miss.
---
--- The declarations visible to each comment line are stored once per distinct set of names, because many lines share
--- the same set. Each set holds only its own names. The names visible to every comment (`everywhere`) are stored
--- once.
local LinkText = require("internal.cosmic.link_text")
local SyntaxLinks = require("internal.build.syntax_links")
local check_memo = require("internal.build.check_memo")
local type near = require("internal.build.fix.near")

local record ReadMemo
  --- The result of reading one file.
  record Read
    settled: SyntaxLinks.Settled
    --- Nil for a file the notes do not compare.
    candidates?: {near.Candidate}
    --- What the file requires and, for a test file, its early returns, which the tree checks read
    --- ([`internal.build.tree_checks.common`]'s `knows`). Nil if a read did not keep them.
    mut requires?: {string}
    mut returns?: {{string}}
  end

  --- Returns `read` encoded as rows.
  encode: function(read: Read): string

  --- Decodes and returns the [`Read`] in `text`, or nil if `text` does not decode. With `light`, what the links read is
  --- left out (`settled` is empty) and only the rows before it are decoded. A run reads every file's candidates,
  --- requires and returns, but the links request a file's own read only when they check its links.
  decode: function(text: string, light?: boolean): Read?

  --- Returns the salt for a read in the tree at `root`: the sources of the code that reads a file and of this memo.
  salt: function(root: string): string
end

function ReadMemo.salt(root: string): string
  -- The code a read runs is the closure of internal.build.fix.read, which loads this memo too.
  return check_memo.salt(root, { "internal/build/fix/read.tl" }, "read 6")
end

local function bit(value: boolean): string
  return if value then "1" else "0" end
end

function ReadMemo.encode(read: ReadMemo.Read): string
  local rows: mut {{string}} = { { "read 2" } }
  local candidates = read.candidates
  if candidates ~= nil then
    rows[#rows + 1] = { "compared" }
    for _, c in ipairs(candidates) do
      rows[#rows + 1] = { "candidate", c.source_symbol, c.text, tostring(c.line), bit(c.method == true) }
    end
  end
  local requires = read.requires
  if requires ~= nil then
    local row: mut {string} = { "requires" }
    for _, name in ipairs(requires) do
      row[#row + 1] = name
    end
    rows[#rows + 1] = row
  end
  local returns = read.returns
  if returns ~= nil then
    rows[#rows + 1] = { "returns" }
    for _, one in ipairs(returns) do
      local row: mut {string} = { "return" }
      for _, part in ipairs(one) do
        row[#row + 1] = part
      end
      rows[#rows + 1] = row
    end
  end
  -- What the links read comes last, after a row of its own, so a light decode stops before it.
  rows[#rows + 1] = { "settled" }
  local settled = read.settled
  for _, block in ipairs(settled.blocks) do
    local starts: mut {string} = {}
    for _, start in ipairs(block.starts or {}) do
      starts[#starts + 1] = tostring(start)
    end
    rows[#rows + 1] = { "block", tostring(block.line), block.text, bit(block.starts ~= nil), table.concat(starts, ",") }
  end
  for name in pairs(settled.module_level) do
    rows[#rows + 1] = { "top", name }
  end
  for name in pairs(settled.everywhere) do
    rows[#rows + 1] = { "every", name }
  end
  -- Record each distinct set once, in the order it first appears across the sorted lines.
  local ids: mut {LinkText.Declared: integer} = {}
  local made = 0
  local lines: mut {integer} = {}
  for line in pairs(settled.lines) do
    lines[#lines + 1] = line
  end
  table.sort(lines)
  for _, line in ipairs(lines) do
    local declared = assert(settled.lines[line])
    local id = ids[declared]
    if id == nil then
      made = made + 1
      id = made
      ids[declared] = id
      local own: mut {string} = {}
      for name in pairs(declared.names) do
        own[#own + 1] = name
      end
      table.sort(own)
      local row: mut {string} = { "set", tostring(id) }
      for _, name in ipairs(own) do
        row[#row + 1] = name
      end
      rows[#rows + 1] = row
      for name, module in pairs(declared.aliases) do
        rows[#rows + 1] = { "alias", tostring(id), name, module }
      end
    end
    rows[#rows + 1] = { "line", tostring(line), tostring(id) }
  end
  return check_memo.encode(rows)
end

function ReadMemo.decode(text: string, light?: boolean): ReadMemo.Read?
  if light == true then
    local stop = text:find("\nsettled\n", 1, true) or text:find("\nsettled$")
    if stop == nil then return nil end
    text = text:sub(1, stop - 1)
  end
  local rows = check_memo.decode(text)
  local head = rows[1]
  if head == nil or head[1] ~= "read 2" then return nil end
  local blocks: mut {LinkText.Block} = {}
  local module_level: mut {string: boolean} = {}
  local everywhere: mut {string: boolean} = {}
  local sets: mut {integer: LinkText.Declared} = {}
  local lines: mut {integer: LinkText.Declared} = {}
  local candidates: mut {near.Candidate}? = nil
  local requires: mut {string}? = nil
  local returns: mut {{string}}? = nil
  for i = 2, #rows do
    local row = assert(rows[i])
    local kind = row[1]
    if kind == "block" then
      local line = math.tointeger(tonumber(row[2] or ""))
      if line == nil then return nil end
      local starts: mut {integer}? = nil
      if row[4] == "1" then
        local held: mut {integer} = {}
        for part in (row[5] or ""):gmatch("[^,]+") do
          local start = math.tointeger(tonumber(part))
          if start == nil then return nil end
          held[#held + 1] = start
        end
        starts = held
      end
      blocks[#blocks + 1] = { line = line, text = row[3] or "", starts = starts }
    elseif kind == "top" then
      module_level[row[2] or ""] = true
    elseif kind == "every" then
      everywhere[row[2] or ""] = true
    elseif kind == "set" then
      local id = math.tointeger(tonumber(row[2] or ""))
      if id == nil then return nil end
      local names: mut {string: boolean} = {}
      for j = 3, #row do
        names[row[j]] = true
      end
      sets[id] = { names = names, everywhere = everywhere, aliases = {} }
    elseif kind == "alias" then
      local set = sets[math.tointeger(tonumber(row[2] or "")) or 0]
      if set == nil then return nil end
      set.aliases[row[3] or ""] = row[4] or ""
    elseif kind == "line" then
      local line = math.tointeger(tonumber(row[2] or ""))
      local set = sets[math.tointeger(tonumber(row[3] or "")) or 0]
      if line == nil or set == nil then return nil end
      lines[line] = set
    elseif kind == "compared" then
      candidates = {}
    elseif kind == "candidate" then
      local line = math.tointeger(tonumber(row[4] or ""))
      if candidates == nil or line == nil then return nil end
      candidates[#candidates + 1] = { source_symbol = row[2] or "", text = row[3] or "", line = line,
        method = if row[5] == "1" then true else nil end }
    elseif kind == "requires" then
      local names: mut {string} = {}
      for j = 2, #row do
        names[#names + 1] = row[j]
      end
      requires = names
    elseif kind == "settled" then
      -- What follows is what the links read.
    elseif kind == "returns" then
      returns = {}
    elseif kind == "return" then
      if returns == nil then return nil end
      local one: mut {string} = {}
      for j = 2, #row do
        one[#one + 1] = row[j]
      end
      returns[#returns + 1] = one
    else
      return nil
    end
  end
  return {
    settled = { blocks = blocks, lines = lines, module_level = module_level, everywhere = everywhere },
    candidates = candidates, requires = requires, returns = returns,
  }
end

return ReadMemo
