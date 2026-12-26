--- What a text means on the desktop: a file or a folder that is there, a line of a file, a site, or an app. A tap, a click
--- with Cmd or Ctrl, `open` and `edit` all ask this, so a word leads to the same place wherever it stands.

local Open = require("cosmic.open")

local record Meant
  --- A place in a line of text, as a click gives it.
  record Spot
    --- the line up to the place
    before: string
    --- the line from the place on
    after: string
    --- the directory that names are read in: `~`, `~/sub` or `/home/tab/sub`; the home directory comes after it
    at: string
  end

  --- What was meant.
  record Target
    --- an `app` is one that was called by its name alone; a `command` and a `comment` are what a rule of the person's gave
    kind: "file" | "folder" | "site" | "app" | "command" | "comment"
    --- whether a rule of the person's gave it
    ruled?: boolean
    --- the name of the file, or of the app's file, or of the folder, which is empty for the home directory; or the address of the site, the line of the command, or the words for the agent
    to: string
    --- the line of the file, from 1
    line?: integer
    column?: integer
    --- the name as it was written, without the line
    name: string
    --- whether `name` was found from the home directory, and not from `at`
    home: boolean
    --- of a spot: how much of the text before the place belongs to it, and how much after
    left: string
    right: string
  end
end

--- How many words on each side may belong to a name with spaces in it.
local WORDS_MOST <const> = 4

--- `text` without what a sentence or a list puts around a name. A name that ends in a dot is rare.
local function plain(text: string): string
  local inside = text:gsub("^[\"'`(<%[{]+", ""):gsub("[\"'`)>%]},;:!?.]+$", "")
  return inside
end

--- `name` as a file of the tab is called, read in the directory `at`, or nil where it leads out of the tab's files.
local function path_of(name: string, at: string): string?
  local function inside(whole: string): string?
    if whole == "~" or whole == "/home/tab" then return "" end
    return whole:match("^~/(.*)$") or whole:match("^/home/tab/(.*)$")
  end
  local whole = inside(name)
  if whole == nil then
    local base = inside(at)
    if name:find("^[/~]") ~= nil or base == nil then return nil end
    whole = base .. "/" .. name
  end
  local parts: mut {string} = {}
  for part in whole:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then return nil end
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return table.concat(parts, "/")
end

--- What is there: each file, and each folder that holds one.
local record There
  files: {string: boolean}
  folders: {string: boolean}
  --- whether any name has a space in it
  spaced: boolean
end

local function there(paths: {string}): There
  local files, folders: mut {string: boolean}, mut {string: boolean} = {}, { [""] = true }
  local spaced = false
  for _, path in ipairs(paths) do
    files[path] = true
    if path:find(" ", 1, true) ~= nil then spaced = true end
    local folder = path:match("^(.*)/[^/]*$")
    while folder ~= nil and folders[folder] == nil do
      folders[folder] = true
      folder = folder:match("^(.*)/[^/]*$")
    end
  end
  return { files = files, folders = folders, spaced = spaced }
end

--- The file or folder `name`, read in `at`.
local function lies(name: string, at: string, all: There, home: boolean): Meant.Target?
  if name == "" then return nil end
  -- The page says so where there is no such window.
  if name:find("^/dev/windows/%w+/settings$") ~= nil then
    return { kind = "file", to = name, name = name, home = false, left = "", right = "" }
  end
  local path = path_of(name, at)
  if path == nil then return nil end
  if all.files[path] == true then
    return { kind = "file", to = path, name = name, home = home, left = "", right = "" }
  end
  if all.folders[path] == true then
    return { kind = "folder", to = path, name = name, home = home, left = "", right = "" }
  end
  return nil
end

--- The file or folder that `text` names, a line of it too: `main.tl:42`, `main.tl:42:7`, and what `grep -n` prints.
local function lined(text: string, at: string, all: There, home: boolean): Meant.Target?
  local found = lies(text, at, all, home)
  if found ~= nil then return found end
  local name, line, rest = text:match("^(.-):(%d+)(.*)$")
  -- What follows a line that `grep` found may name another file: where it has more than one word, the name is not this one.
  if name == nil or line == nil or rest == nil or (rest ~= "" and rest:sub(1, 1) ~= ":") or rest:find("%s") ~= nil then
    return nil
  end
  local got = lies(name, at, all, home)
  if got == nil or got.kind ~= "file" then return nil end
  local column = rest:match("^:(%d+)$") or rest:match("^:(%d+):")
  return {
    kind = got.kind, to = got.to, name = name, home = home, left = "", right = "",
    line = math.tointeger(tonumber(line)), column = if column ~= nil then math.tointeger(tonumber(column)) else nil end,
  }
end

--- Whether `text` is the address of a site that can stand in a line for the shell: printable signs alone, and no quote.
local function site(text: string): boolean
  return text:find("^https?://[!-&(-~]+$") ~= nil
end

--- How much of `text`, which begins with an address, the address is: up to a bracket that closes what began before it, or to
--- the quote `quote` that stands before it, and without what ends a sentence.
local function address(text: string, quote: string): string
  local opened: mut {string} = {}
  local closes <const>: {string: string} = { ["("] = ")", ["["] = "]", ["{"] = "}" }
  local url = text
  for at = 1, #text do
    local sign = text:sub(at, at)
    local close = closes[sign]
    if close ~= nil then
      opened[#opened + 1] = close
    elseif sign == ")" or sign == "]" or sign == "}" then
      if opened[#opened] ~= sign then
        url = text:sub(1, at - 1)
        break
      end
      opened[#opened] = nil
    elseif sign == quote then
      url = text:sub(1, at - 1)
      break
    end
  end
  local inside = url:gsub("[.,;:!?'*]+$", "")
  return inside
end

--- The site whose address a word is, or holds around the place between `left` and `right`, as `[x](https://a.example/?b=1)` does.
local function site_in(left: string, right: string): Meant.Target?
  local word, from = left .. right, 1
  while true do
    local first, last = word:find("https?://[^\"<>`|]+", from)
    if first == nil or last == nil or first > #left + 1 then return nil end
    local quote = if first > 1 and word:sub(first - 1, first - 1) == "'" then "'" else "" end
    local url = address(word:sub(first, last), quote)
    last = first + #url - 1
    if last >= #left and site(url) then
      return { kind = "site", to = url, name = url, home = false, left = word:sub(first, #left), right = word:sub(#left + 1, last) }
    end
    from = math.max(last, first) + 1
  end
end

--- What the person's `rules` ([`cosmic.open`]) make of the place between `before` and `after`, or of all of `after` where `whole`: the first that
--- fits, and whose file is one of `paths`.
function Meant.ruled(rules: {Open.Rule}, before: string, after: string, whole: boolean, paths: {string}): Meant.Target?
  for _, one in ipairs((if whole then Open.find_whole(rules, after) else Open.find(rules, before, after) end)) do
    local got: Meant.Target? = nil
    if one.kind == "file" then
      got = lined(one.to, "~", there(paths), true)
    elseif one.kind == "site" then
      if site(one.to) then
        got = { kind = "site", to = one.to, name = one.to, home = false, left = "", right = "" }
      end
    else
      got = { kind = if one.kind == "command" then "command" else "comment" end, to = one.to, name = one.to, home = false, left = "", right = "" }
    end
    if got ~= nil and got.kind ~= "folder" then
      return { kind = got.kind, to = got.to, line = got.line, column = got.column, name = got.name, home = got.home, left = one.left, right = one.right, ruled = true }
    end
  end
  return nil
end

--- What the whole of `text` means, among the files `paths`, read in the directory `at`. `home` looks from the home directory
--- too, where nothing is there in `at`, and for an app of that name.
function Meant.named(text: string, at: string, paths: {string}, home: boolean): Meant.Target?
  if site(text) then
    return { kind = "site", to = text, name = text, home = false, left = "", right = "" }
  end
  local all = there(paths)
  local found = lined(text, at, all, false)
  if not home or (found ~= nil and found.kind == "file") then return found end
  -- From the home directory, `/notes.md` is `notes.md`: the tab has no other files.
  local from_home = lined(text, "~", all, true) or lined(text:gsub("^/+", "", 1), "~", all, true)
  if from_home ~= nil and from_home.kind == "file" then return from_home end
  -- A folder can only be listed: an app of its name comes before it.
  local file = "apps/" .. text .. ".tl"
  if all.files[file] == true then
    return { kind = "app", to = file, name = text, home = true, left = "", right = "" }
  end
  return found or from_home
end

--- What the text around a place means, among the files `paths`: the longest name that is there, so that `my notes.md` is one
--- name where such a file is.
function Meant.find(spot: Meant.Spot, paths: {string}): Meant.Target?
  local all = there(paths)
  -- Where a part of the text may begin and end: at the word around the place, and at its neighbours.
  local word_left, word_right = spot.before:match("%S*$") or "", spot.after:match("^%S*") or ""
  if word_left == "" and word_right == "" then return nil end
  local site_there = site_in(word_left, word_right)
  if site_there ~= nil then return site_there end
  local lefts, rights: mut {string}, mut {string} = { word_left }, { word_right }
  if all.spaced then
    for _ = 1, WORDS_MOST do
      local left, right = lefts[#lefts], rights[#rights]
      if left == nil or right == nil then break end
      local more = spot.before:sub(1, #spot.before - #left):match("%S+%s+$")
      if more ~= nil then lefts[#lefts + 1] = more .. left end
      more = spot.after:sub(#right + 1):match("^%s+%S+")
      if more ~= nil then rights[#rights + 1] = right .. more end
    end
  end
  local parts: mut {{string}} = {}
  for _, left in ipairs(lefts) do
    for _, right in ipairs(rights) do
      parts[#parts + 1] = { left, right }
    end
  end
  table.sort(parts, function(a: {string}, b: {string}): boolean
    return #(a[1] or "") + #(a[2] or "") > #(b[1] or "") + #(b[2] or "")
  end)
  -- Then what lies between two signs of the word: `[notes](notes.md)`, `file=main.tl`, `notes.md:the words that grep found`.
  for _, around in ipairs({ "[%s\"'`()<>%[%]{}=,;|]", "[%s\"'`()<>%[%]{}=,;|:]" }) do
    local left, right = word_left, word_right
    local cut = left:find(around .. "[^" .. around:sub(2) .. "*$")
    if cut ~= nil then left = left:sub(cut + 1) end
    cut = right:find(around)
    if cut ~= nil then right = right:sub(1, cut - 1) end
    parts[#parts + 1] = { left, right }
  end
  for _, part in ipairs(parts) do
    local left, right = part[1] or "", part[2] or ""
    local whole = left .. right
    local got: Meant.Target? = nil
    for _, name in ipairs({ whole, plain(whole) }) do
      if got == nil then got = lined(name, spot.at, all, false) or lined(name, "~", all, true) end
    end
    if got ~= nil then
      return {
        kind = got.kind, to = got.to, line = got.line, column = got.column,
        name = got.name, home = got.home, left = left, right = right,
      }
    end
  end
  return nil
end

return Meant
