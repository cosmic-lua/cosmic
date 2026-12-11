--- The `TODO:` comments of the tree as rows an item can point at.
---
--- A row has a key that survives line moves: its path, a `#`, and the first
--- ten hex digits of the SHA-256 of its text with the case and the spaces
--- normalized. TODOs with the same text in the same file are told apart by
--- the line that follows each (the first that is neither blank nor part of a
--- TODO): `.` and the first four hex digits of its hash. Deleting one of
--- them leaves the key of the others as it was. Two with the same line after
--- them get `.2`, `.3` and so on past the first. An item keeps the key of the TODO it tracks in
--- `code_ref`, so a later read of the tree tells whether the TODO is
--- still there.

local Hash = require("cosmic.hash")

local record Code
  --- One TODO comment.
  record Row
    key: string
    path: string
    line: integer
    --- The TODO's last line, or nil where it is not known.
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
    --- The TODO's last line, or nil where it is not known.
    last?: integer
    text: string
    --- The date of the last commit on the line, or "".
    date: string
    --- The abbreviated commit, or "".
    commit: string
    --- The first line after the TODO that is neither blank nor part of a
    --- TODO, or nil where it is not known. It tells a repeated TODO from its twins.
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

--- The key of a TODO, before repeats are numbered.
--- @param path the file
--- @param text the TODO's text
function Code.key(path: string, text: string): string
  return path .. "#" .. Hash.hex_sha256(normal(text)):sub(1, 10)
end

--- Rows, with keys, from TODOs in file and line order.
--- @param found the TODOs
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

--- The path and line a word names as `path:line` (or `path:line:column`,
--- as a compiler prints it, with a leading `./` dropped), where the path
--- is one of `paths`; "" for any other word, which is searched as text.
local function at_line(word: string, paths: {string: boolean}): (string, integer)
  local path, line = word:match("^(.-):(%d+):%d+:?$")
  if path == nil then path, line = word:match("^(.-):(%d+):?$") end
  if path == nil or line == nil then return "", 0 end
  path = path:gsub("^%./", "")
  if paths[path] ~= true then return "", 0 end
  return path, math.tointeger(tonumber(line)) or 0
end

--- The TODOs `path:line` words name, by file and first line: the TODO
--- whose lines hold the line, or, where a row's last line is not known, the
--- last TODO of the file that starts at or above it. The other words are
--- returned to search as text.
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

--- The TODOs whose path or text has every one of `words`, case aside. A
--- word `path:line`, whose path is a TODO's file, keeps only the TODO
--- that holds the line ([`at_lines`]); several such words keep each one's.
--- @param rows the TODOs
--- @param words the words; none keeps every row
--- @param pattern a Lua pattern the path must match, or nil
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

--- Whether a TODO waits on the pin, a prerelease or a release.
--- @param row the TODO
function Code.pinned(row: Code.Row): boolean
  local text = row.text:lower()
  return text:find("%f[%a]pin%f[%A]") ~= nil or text:find("prerelease", 1, true) ~= nil or
    text:find("%f[%a]release%f[%A]") ~= nil
end

--- The rows a listing keeps: with `logged`, those an item tracks; with
--- `unlogged`, those none tracks; with `pin`, those that wait on the pin.
--- @param rows the TODOs
--- @param tracked the title of the item that tracks each key
--- @param only which rows to keep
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

--- The rows oldest first, by date; rows with no date come last.
--- @param rows the TODOs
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

--- One line for a TODO: `path:line date commit [item T] text {key}`.
--- @param row the TODO
--- @param title the title of the item that tracks it, or nil
--- @param most the most bytes of text shown
function Code.line(row: Code.Row, title: string?, most: integer): string
  local stamp = (if row.date ~= "" then " " .. row.date .. " " .. row.commit
    elseif row.commit ~= "" then " ? " .. row.commit else "" end)
  local mark = (if title ~= nil then " [item " .. title .. "]" else " [no item]" end)
  return row.path .. ":" .. tostring(row.line) .. stamp .. mark .. " " .. short(row.text, most) .. "  {" .. row.key .. "}"
end

--- The row with `key`, or nil.
--- @param rows the TODOs
--- @param key the key
function Code.find(rows: {Code.Row}, key: string): Code.Row?
  for _, row in ipairs(rows) do
    if row.key == key then return row end
  end
  return nil
end

--- The name a file goes by for a moved TODO: its base name without the
--- extension, or, for an `init` file, the directory's name.
local function stem(path: string): string
  local dir, base = path:match("^(.-)/?([^/]*)$")
  local name = (base or path):gsub("%.[^.]*$", "")
  if name == "init" and dir ~= nil and dir ~= "" then
    name = dir:match("([^/]*)$") or name
  end
  return name
end

--- The least word share for a TODO in the same file to count as the
--- item's TODO after a change; one in another file needs more.
local SAME_FILE_ALIKE = 0.5
local OTHER_FILE_ALIKE = 0.8

--- How far the best TODO in another file must read closer than the next.
local OTHER_FILE_MARGIN = 0.1

--- What the tree says about a key an item holds. A TODO is found under its
--- key; else reading like the item's text in its own file ("changed"); else
--- with the same text in another file (a moved file: "moved"); else reading
--- closer still like it in one other file ("changed").
--- @param rows the TODOs
--- @param key the key
--- @param alike the word-share function of two texts, 0 to 1
--- @param said the text the item holds, to find a changed TODO; "" for none
--- @param taken keys other items hold, which are never this item's TODO; nil for none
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
    -- The same text in another file: the key's hash, with or without what
    -- told twins apart. Where several files have it, the one named like
    -- the old file is it; else none is.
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
  -- Another file's TODO that reads alike counts only past the higher bar,
  -- and only where no second one comes close.
  if elsewhere ~= nil and elsewhere_score >= OTHER_FILE_ALIKE and elsewhere_score - runner_up >= OTHER_FILE_MARGIN then
    return { state = "changed", row = elsewhere }
  end
  return { state = "gone", row = nil }
end

--- A draft's `what` from a TODO: its text, cut to fit.
--- @param row the TODO
function Code.what(row: Code.Row): string
  local text = row.text
  if #text < 40 then text = "The TODO in " .. row.path .. " says: " .. text end
  return short(text, Code.WHAT_MOST)
end

return Code
