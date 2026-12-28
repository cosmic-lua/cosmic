--- Represents `TODO:` comments in the tree as rows an item can point at.
---
--- A row has a key that survives line moves: its path, `#`, and the first ten hex digits of the SHA-256 of its text
--- with case and spaces normalized. TODOs with the same text in the same file are distinguished by the line that
--- follows each (the first line that is neither blank nor part of a TODO): `.` and the first four hex digits of its
--- hash. Deleting one of them leaves the keys of the others unchanged. Two with the same following line get `.2`,
--- `.3`, and so on past the first. An item keeps the key of the TODO it tracks in `code_ref`, so a later read of the
--- tree tells whether the TODO is still present.

local Hash = require("cosmic.hash")

local record Code
  --- One TODO comment.
  record Row
    key: string
    path: string
    line: integer
    --- The TODO's last line, or nil if unknown.
    last?: integer
    --- The date of the last commit that touched the line, or "".
    date: string
    --- The abbreviated commit, with a leading `^` for a boundary commit; or "".
    commit: string
    text: string
  end

  --- One TODO as the index holds it.
  record Source
    path: string
    line: integer
    --- The TODO's last line, or nil if unknown.
    last?: integer
    text: string
    --- The date of the last commit on the line, or "".
    date: string
    --- The abbreviated commit, or "".
    commit: string
    --- The first line after the TODO that is neither blank nor part of a TODO, or nil if unknown. It distinguishes a
    --- repeated TODO from duplicates.
    after?: string
  end

  --- What the tree says about one key.
  record Found
    --- "present", "moved" (another file has the same TODO), "changed" (a
    --- TODO reads alike under another key) or "gone".
    state: string
    row: Row?
  end

  --- Which rows [`Code.only`] keeps.
  record Only
    logged?: boolean
    unlogged?: boolean
    pin?: boolean
  end

  --- What a TODO of the tree needs of an item's text to be logged.
  WHAT_MOST: integer
end

Code.WHAT_MOST = 400

local function normal(text: string): string
  return (text:lower():gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- Returns the key of a TODO, before repeats are numbered.
function Code.key(path: string, text: string): string
  return path .. "#" .. Hash.hex_sha256(normal(text)):sub(1, 10)
end

--- Returns rows with keys from TODOs in file and line order.
function Code.rows(found: {Code.Source}): {Code.Row}
  local rows: mut {Code.Row} = {}
  local bases: mut {string} = {}
  local total: mut {string: integer} = {}
  for _, each in ipairs(found) do
    local base = Code.key(each.path, each.text)
    bases[#bases + 1] = base
    total[base] = (total[base] or 0) + 1
  end
  local seen: mut {string: integer} = {}
  for index, each in ipairs(found) do
    local base = assert(bases[index], "every TODO has a base key")
    local key = base
    if (total[base] or 1) > 1 then
      local after = each.after
      if after ~= nil then
        key = base .. "." .. Hash.hex_sha256(normal(after)):sub(1, 4)
      end
      local count = (seen[key] or 0) + 1
      seen[key] = count
      if count > 1 then key = key .. "." .. tostring(count) end
    end
    rows[#rows + 1] = {
      key = key, path = each.path,
      line = each.line, last = each.last, date = each.date, commit = each.commit, text = each.text,
    }
  end
  return rows
end

--- Returns the path and line that `word` names as `path:line` (or `path:line:column`, as a compiler prints it, with a
--- leading `./` dropped) if the path is in `paths`. Returns "" for any other word, which is searched as text.
local function at_line(word: string, paths: {string: boolean}): (string, integer)
  local path, line = word:match("^(.-):(%d+):%d+:?$")
  if path == nil then path, line = word:match("^(.-):(%d+):?$") end
  if path == nil or line == nil then return "", 0 end
  path = path:gsub("^%./", "")
  if paths[path] ~= true then return "", 0 end
  return path, math.tointeger(tonumber(line)) or 0
end

--- Returns the TODOs matched by `path:line` words, indexed by file and first line, along with the remaining words to
--- search as text. For each `path:line`, it selects the TODO spanning that line, or if a row's last line is unknown,
--- the last TODO in the file starting at or above that line.
local function at_lines(rows: {Code.Row}, words: {string}): ({string: {integer: boolean}}, {string}, boolean)
  local paths: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    paths[row.path] = true
  end
  local wanted: mut {string: mut {integer}} = {}
  local rest: mut {string} = {}
  local named = false
  for _, word in ipairs(words) do
    local path, line = at_line(word, paths)
    if path ~= "" then
      named = true
      local lines = wanted[path] or {}
      lines[#lines + 1] = line
      wanted[path] = lines
    else
      rest[#rest + 1] = word
    end
  end
  local starts: mut {string: {integer: boolean}} = {}
  for path, lines in pairs(wanted) do
    local held: mut {integer: boolean} = {}
    for _, line in ipairs(lines) do
      local best = 0
      for _, row in ipairs(rows) do
        if row.path == path and row.line <= line and row.line > best and (row.last == nil or line <= row.last) then
          best = row.line
        end
      end
      if best > 0 then held[best] = true end
    end
    starts[path] = held
  end
  return starts, rest, named
end

--- Returns the TODOs whose path or text contains all of `words`, ignoring case. A `path:line` word whose path is a
--- TODO's file keeps only the TODO that holds that line ([`at_lines`]); several such words keep the TODO for each. If
--- `words` is empty, all rows are kept. `pattern` is a Lua pattern the path must match, or nil.
function Code.match(rows: {Code.Row}, words: {string}, pattern: string?): {Code.Row}
  local starts, rest, named = at_lines(rows, words)
  local out: mut {Code.Row} = {}
  for _, row in ipairs(rows) do
    local hay = (row.path .. " " .. row.text):lower()
    local held = starts[row.path]
    local all = not named or (held ~= nil and held[row.line] == true)
    for _, word in ipairs(rest) do
      if not all then break end
      if hay:find(word:lower(), 1, true) == nil then all = false end
    end
    if all and (pattern == nil or row.path:find(pattern, 1, true) ~= nil) then
      out[#out + 1] = row
    end
  end
  return out
end

--- Returns true if `row` waits on the pin, a prerelease, or a release.
function Code.pinned(row: Code.Row): boolean
  local text = row.text:lower()
  return text:find("%f[%a]pin%f[%A]") ~= nil or text:find("prerelease", 1, true) ~= nil or
    text:find("%f[%a]release%f[%A]") ~= nil
end

--- Returns the rows filtered by `only`: `logged` keeps rows tracked by an item, `unlogged` keeps rows tracked by no
--- item, and `pin` keeps rows that wait on the pin. `tracked` maps each key to the title of the item tracking it.
function Code.only(rows: {Code.Row}, tracked: {string: string}, only: Code.Only): {Code.Row}
  local out: mut {Code.Row} = {}
  for _, row in ipairs(rows) do
    local held = tracked[row.key] ~= nil
    if (only.pin ~= true or Code.pinned(row)) and not (only.unlogged == true and held) and
        not (only.logged == true and not held) then
      out[#out + 1] = row
    end
  end
  return out
end

--- Returns `rows` sorted oldest first by date, with undated rows last.
function Code.oldest(rows: {Code.Row}): {Code.Row}
  local out: mut {Code.Row} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = row
  end
  table.sort(out, function(a: Code.Row, b: Code.Row): boolean
    local da, db = (if a.date == "" then "9999" else a.date end), (if b.date == "" then "9999" else b.date end)
    if da ~= db then return da < db end
    return a.key < b.key
  end)
  return out
end

local function short(text: string, most: integer): string
  if #text <= most then return text end
  local cut = most - 3
  while cut > 0 do
    local byte = text:byte(cut + 1)
    if byte == nil or byte < 0x80 or byte >= 0xC0 then break end
    cut = cut - 1
  end
  return text:sub(1, cut) .. "..."
end

--- Returns one line for a TODO: `path:line date commit [item T] text {key}`. `title` is the title of the item that
--- tracks the TODO, or nil. `most` is the maximum number of bytes of text shown.
function Code.line(row: Code.Row, title: string?, most: integer): string
  local stamp = (if row.date ~= "" then " " .. row.date .. " " .. row.commit
    elseif row.commit ~= "" then " ? " .. row.commit else "" end)
  local mark = (if title ~= nil then " [item " .. title .. "]" else " [no item]" end)
  return row.path .. ":" .. tostring(row.line) .. stamp .. mark .. " " .. short(row.text, most) .. "  {" .. row.key .. "}"
end

--- Returns the row with `key`, or nil if none matches.
function Code.find(rows: {Code.Row}, key: string): Code.Row?
  for _, row in ipairs(rows) do
    if row.key == key then return row end
  end
  return nil
end

--- Returns the name a file goes by for a moved TODO: its base name without the extension, or the directory's name for
--- an `init` file.
local function stem(path: string): string
  local dir, base = path:match("^(.-)/?([^/]*)$")
  local name = (base or path):gsub("%.[^.]*$", "")
  if name == "init" and dir ~= nil and dir ~= "" then
    name = dir:match("([^/]*)$") or name
  end
  return name
end

--- The minimum word share for a TODO in the same file to match the item's TODO after a change. A TODO in another file
--- requires a higher share.
local SAME_FILE_ALIKE = 0.5
local OTHER_FILE_ALIKE = 0.8

--- The minimum score margin by which the best TODO in another file must beat the runner-up.
local OTHER_FILE_MARGIN = 0.1

--- Returns the tree's state for `key`. It looks for a match in this order: the exact key ("present"), similar text in
--- the same file ("changed"), the same text in another file ("moved"), or more closely matching text in one other
--- file ("changed"). `alike` returns the word-share score of two texts from 0 to 1. `said` is the item's text for
--- finding a changed TODO, or "" if none. `taken` is the set of keys held by other items, which are excluded, or nil
--- if none.
function Code.state(rows: {Code.Row}, key: string, alike: function(string, string): number, said: string,
                    taken?: {string: boolean}): Code.Found
  local row = Code.find(rows, key)
  if row ~= nil then return { state = "present", row = row } end
  -- A repeated TODO's key ends in what follows it; with its twins gone it
  -- has the plain key, and is the same TODO.
  local plain = key:match("^(.-#%x%x%x%x%x%x%x%x%x%x)%.")
  if plain ~= nil then
    local sole = Code.find(rows, plain)
    if sole ~= nil then return { state = "present", row = sole } end
  end
  local function free(other: Code.Row): boolean
    return taken == nil or taken[other.key] ~= true
  end
  local path, tail = key:match("^(.-)#(%x%x%x%x%x%x%x%x%x%x.*)$")
  -- A TODO edited in its own file comes first: the same old text in
  -- another file is then a copy, not this TODO.
  local best: Code.Row? = nil
  local best_score = 0.0
  local elsewhere: Code.Row? = nil
  local elsewhere_score = 0.0
  local runner_up = 0.0
  if said ~= "" then
    for _, other in ipairs(rows) do
      if free(other) then
        local score = alike(said, other.text)
        if other.path == path then
          if score > best_score then best, best_score = other, score end
        elseif score > elsewhere_score then
          elsewhere, elsewhere_score, runner_up = other, score, elsewhere_score
        elseif score > runner_up then
          runner_up = score
        end
      end
    end
  end
  if best ~= nil and best_score >= SAME_FILE_ALIKE then
    return { state = "changed", row = best }
  end
  if path ~= nil and tail ~= nil then
    -- Match the same text in another file by the key's hash, with or without the duplicate suffix. If several files
    -- have the text, pick the file named like the old one; otherwise match none.
    local hash = tail:sub(1, 10)
    local same: mut {Code.Row} = {}
    for _, other in ipairs(rows) do
      if other.path ~= path and free(other) then
        local other_tail = other.key:match("#(%x%x%x%x%x%x%x%x%x%x.*)$")
        if other_tail ~= nil and other_tail:sub(1, 10) == hash then same[#same + 1] = other end
      end
    end
    local exact: mut {Code.Row} = {}
    for _, other in ipairs(same) do
      if other.key:match("#(%x%x%x%x%x%x%x%x%x%x.*)$") == tail then exact[#exact + 1] = other end
    end
    local pool: {Code.Row} = (if #exact > 0 then exact else same end)
    if #pool == 1 then return { state = "moved", row = pool[1] } end
    if #pool > 1 then
      local named: mut {Code.Row} = {}
      for _, other in ipairs(pool) do
        if stem(other.path) == stem(path) then named[#named + 1] = other end
      end
      if #named == 1 then return { state = "moved", row = named[1] } end
    end
  end
  -- A similar TODO in another file counts only above the higher threshold, and only if no second candidate comes
  -- close.
  if elsewhere ~= nil and elsewhere_score >= OTHER_FILE_ALIKE and elsewhere_score - runner_up >= OTHER_FILE_MARGIN then
    return { state = "changed", row = elsewhere }
  end
  return { state = "gone", row = nil }
end

--- Returns a draft's `what` from a TODO: its text, cut to fit.
function Code.what(row: Code.Row): string
  local text = row.text
  if #text < 40 then text = "The TODO in " .. row.path .. " says: " .. text end
  return short(text, Code.WHAT_MOST)
end

return Code
