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
    --- "present", "changed" (the file has a TODO that reads alike under
    --- another key) or "gone".
    state: string
    row: Row?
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
      line = each.line, date = each.date, commit = each.commit, text = each.text,
    }
  end
  return rows
end

--- The TODOs whose path or text has every one of `words`, case aside.
--- @param rows the TODOs
--- @param words the words; none keeps every row
--- @param pattern a Lua pattern the path must match, or nil
function Code.match(rows: {Code.Row}, words: {string}, pattern: string?): {Code.Row}
  local out: mut {Code.Row} = {}
  for _, row in ipairs(rows) do
    local hay = (row.path .. " " .. row.text):lower()
    local all = true
    for _, word in ipairs(words) do
      if hay:find(word:lower(), 1, true) == nil then
        all = false
        break
      end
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

--- What the tree says about a key an item holds.
--- @param rows the TODOs
--- @param key the key
--- @param alike the word-share function of two texts, 0 to 1
--- @param said the text the item holds, to find a changed TODO; "" for none
function Code.state(rows: {Code.Row}, key: string, alike: function(string, string): number, said: string): Code.Found
  local row = Code.find(rows, key)
  if row ~= nil then return { state = "present", row = row } end
  -- A repeated TODO's key ends in what follows it; with its twins gone it
  -- has the plain key, and is the same TODO.
  local plain = key:match("^(.-#%x%x%x%x%x%x%x%x%x%x)%.")
  if plain ~= nil then
    local sole = Code.find(rows, plain)
    if sole ~= nil then return { state = "present", row = sole } end
  end
  local path = key:match("^(.-)#")
  local best: Code.Row? = nil
  local best_score = 0.0
  if path ~= nil and said ~= "" then
    for _, other in ipairs(rows) do
      if other.path == path then
        local score = alike(said, other.text)
        if score > best_score then best, best_score = other, score end
      end
    end
  end
  if best ~= nil and best_score >= 0.5 then return { state = "changed", row = best } end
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
